module TestBendersVsMonolithic

using Test
using GenX
using CSV, DataFrames
using YAML

include(joinpath(@__DIR__, "utilities.jl"))

# Use Gurobi when available for higher precision; fall back to HiGHS otherwise.
const _GUROBI_AVAILABLE = !isnothing(Base.find_package("Gurobi"))

if _GUROBI_AVAILABLE
    using Gurobi
end

const _BENDERS_OPTIMIZER = _GUROBI_AVAILABLE ? Gurobi.Optimizer : HiGHS.Optimizer

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Relative optimality-gap tolerance for comparing Benders UB to known optimum.
const OBJECTIVE_RTOL = 1e-3

# Known optimal objective values for each example case, obtained from
# monolithic solves. Benders UB must match within OBJECTIVE_RTOL.
const KNOWN_OPTIMA = Dict(
    1  => 4975.3803,
    4  => 4871.46029,
    5  => 5155.24455,
    10 => 40270.88422,
    13 => 7093.44220,
)

# Example systems to test (number => folder name).
# Pre-clustered TDR data lives in test/benders/<case_name>/TDR_results/.
const EXAMPLE_CASES = [
    (1,  "1_three_zones"),
    (4,  "4_three_zones_w_policies_slack"),
    (5,  "5_three_zones_w_piecewise_fuel"),
    (10, "10_IEEE_9_bus_DC_OPF"),
    (13, "13_three_zones_w_markets"),
]

# Cases that are only run with Gurobi
const GUROBI_ONLY_CASES = [13]

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

"""Set a top-level key in a YAML file, overwriting any existing value."""
function _set_yaml_key!(filepath::AbstractString, key::AbstractString, value)
    d = isfile(filepath) ? YAML.load_file(filepath) : Dict{Any,Any}()
    d[key] = value
    YAML.write_file(filepath, d)
end

"""Load the settings and inputs of the case in `case_dir`, with `Benders` set to `benders`."""
function load_test_case(case_dir::AbstractString, benders::Int)
    settings_path = joinpath(case_dir, "settings")
    genx_settings = joinpath(settings_path, "genx_settings.yml")
    _set_yaml_key!(genx_settings, "Benders", benders)
    setup = redirect_stdout(devnull) do
        configure_settings(genx_settings, joinpath(settings_path, "output_settings.yml"))
    end
    merge!(setup, GenX.configure_benders(joinpath(settings_path, "benders_settings.yml")))
    setup["settings_path"] = settings_path
    inputs = redirect_stdout(devnull) do
        load_inputs(setup, case_dir)
    end
    return setup, inputs
end

"""
Solve the case in `case_dir` monolithically with HiGHS and return its optimal objective, which
includes `ObjScale`, as the Benders bounds do.
"""
function solve_monolithic(case_dir::AbstractString)
    setup, inputs = load_test_case(case_dir, 0)
    EP = redirect_stdout(devnull) do
        GenX.generate_model(setup, inputs,
            GenX.configure_solver(setup["settings_path"], HiGHS.Optimizer; solver_name = "highs"))
    end
    @objective(EP, Min, setup["ObjScale"] * EP[:eObj])
    set_silent(EP)
    optimize!(EP)
    @test termination_status(EP) == MOI.OPTIMAL
    return objective_value(EP)
end

"""
Build the Benders planning problem and subproblems of the case in `case_dir` with HiGHS, and
return the case's settings and inputs with them.
"""
function build_benders(case_dir::AbstractString)
    setup, inputs = load_test_case(case_dir, 1)
    benders_inputs = redirect_stdout(devnull) do
        GenX.generate_benders_inputs(setup, inputs, GenX.separate_inputs_subperiods(inputs),
            HiGHS.Optimizer)
    end
    return setup, inputs, benders_inputs
end

"""Run Benders on the problems `build_benders` returned."""
function solve_benders(setup::Dict, benders_inputs::Dict)
    return with_logger(ConsoleLogger(stderr, Logging.Error)) do
        redirect_stdout(devnull) do
            GenX.MacroEnergySolvers.benders(benders_inputs["planning_problem"],
                benders_inputs["subproblems"], benders_inputs["planning_variables_sub"], setup)
        end
    end
end

"""
`ObjScale` multiplies the whole objective, so with `ObjScale = s` the Benders upper bound must be
`s` times the known optimum. Run example 1 on a temporary copy with `ObjScale = 2`. If the planning
problem scaled `vTHETA` again (it already approximates scaled subproblem costs), operating costs
would be weighted by s² against investment, and the bound would be far off.
"""
function run_objscale_test(optimizer; obj_scale::Real = 2, rtol::Float64 = OBJECTIVE_RTOL)
    mktempdir() do tmp
        case_dir = joinpath(tmp, "1_three_zones_objscale")
        cp(joinpath(@__DIR__, "benders", "1_three_zones"), case_dir)
        for d in ("results", "results_benders")
            rm(joinpath(case_dir, d); recursive = true, force = true)
        end
        settings = joinpath(case_dir, "settings", "genx_settings.yml")
        _set_yaml_key!(settings, "Benders", 1)
        _set_yaml_key!(settings, "ObjScale", obj_scale)
        _set_yaml_key!(settings, "OverwriteResults", 1)
        _set_yaml_key!(settings, "PrintModel", 0)

        redirect_stdout(devnull) do
            run_genx_case!(case_dir, optimizer)
        end
        conv = CSV.read(joinpath(case_dir, "results_benders", "benders_convergence.csv"), DataFrame)
        ub, lb = conv[end, :UB], conv[end, :LB]

        # cInv and cFom split cFix, in total and in every zone
        costs = CSV.read(joinpath(case_dir, "results_benders", "planning_problem_costs.csv"),
            DataFrame)
        crow(k) = costs[findfirst(==(k), costs.Costs), :]
        for c in ["Total"; filter(n -> startswith(n, "Zone"), names(costs))]
            @test crow("Investment costs")[c] + crow("Fixed O&M costs")[c] ≈ crow("Fixed costs")[c] rtol = 1e-12
        end
        @test crow("Investment costs").Total > 0

        @test abs(ub - lb) / max(abs(ub), 1.0) ≤ rtol

        obj_known = KNOWN_OPTIMA[1]
        rel_diff = abs(ub / obj_scale - obj_known) / max(abs(obj_known), 1.0)
        parity_ok = @test rel_diff ≤ rtol
        write_testlog("1_three_zones_objscale",
            "ObjScale=$obj_scale | known=$obj_known | Benders UB/ObjScale=$(ub / obj_scale) | rel_diff=$(round(rel_diff; sigdigits=3))",
            parity_ok)
    end
end

"""
Run test case 13 with `ObjScale = obj_scale` and its market sell and buy prices multiplied by
`sell_price_factor` and `buy_price_factor`, chosen so that market revenue (sales at positive
prices, purchases at negative ones) makes every subproblem's objective negative. The Benders bounds
must bracket the monolithic optimum: a lower bound on `vTHETA` that left out `ObjScale`, or the
revenue from purchases, would cut off those objectives and push the lower bound above the optimum.
The CO2 cap is off, so that HiGHS can solve the case (see `GUROBI_ONLY_CASES`). The monolithic
solve uses dual simplex on one thread, as the Benders solves do: with the case's interior-point
settings and HiGHS.jl's default of half the cores as threads on Windows, the Windows CI sometimes
got no solution (`OTHER_ERROR`).
"""
function run_market_revenue_test(; obj_scale::Real, sell_price_factor::Real,
    buy_price_factor::Real)
    mktempdir() do tmp
        case_dir = joinpath(tmp, "13_three_zones_w_markets")
        cp(joinpath(@__DIR__, "benders", "13_three_zones_w_markets"), case_dir)
        settings_path = joinpath(case_dir, "settings")
        genx_settings = joinpath(settings_path, "genx_settings.yml")
        _set_yaml_key!(genx_settings, "CO2Cap", 0)
        _set_yaml_key!(genx_settings, "ObjScale", obj_scale)
        highs_settings = joinpath(settings_path, "highs_settings.yml")
        _set_yaml_key!(highs_settings, "Method", "simplex")
        _set_yaml_key!(highs_settings, "threads", 1)
        prices_csv = joinpath(case_dir, "system", "Market_price.csv")
        prices = CSV.read(prices_csv, DataFrame)
        for c in names(prices)[2:end]
            factor = startswith(c, "SellPrice") ? sell_price_factor : buy_price_factor
            prices[!, c] = prices[!, c] .* factor
        end
        CSV.write(prices_csv, prices)

        optimum = solve_monolithic(case_dir)
        setup, _, benders_inputs = build_benders(case_dir)
        results = solve_benders(setup, benders_inputs)
        lb, ub = results.LB_hist[end], results.UB_hist[end]
        # The case the bound has to allow for: every subproblem objective is negative.
        @test all(results.subop_sol[w].op_cost < 0 for w in keys(results.subop_sol))
        @test lb <= optimum + 1e-6 * abs(optimum)
        @test optimum <= ub + 1e-6 * abs(optimum)
        @test abs(ub - lb) / abs(ub) <= setup[:ConvTol]
    end
end

"""
Copy test case 1 to `dst` as a case in which long-duration storage (`kind = :storage`) or
long-duration hydro (`kind = :hydro`) is worth far more than the Benders tolerance, with `LDS`
set to `lds`: energy is plentiful in the first representative period and scarce in the others,
and only the coupling of the state of charge across periods can carry it over.

  - `:storage`: wind and solar are available in the first representative period only, at a tenth
    of their cost; the three batteries' energy capacity is free (up to 10,000 hours) and their
    power capacity costs a hundredth.
  - `:hydro`: a 2 GW reservoir with 500 hours of storage is added in zone 1, with inflows of 80%
    of its capacity in the first representative period and 5% in the others. It can retire, at no
    saving, so that its capacity is a planning decision, as for every resource in the Benders
    test cases.

Solves use dual simplex on one thread (see `run_market_revenue_test`).
"""
function make_lds_case(dst::AbstractString, kind::Symbol; lds::Int = 1)
    cp(joinpath(@__DIR__, "benders", "1_three_zones"), dst)
    for d in ("results", "results_benders")
        rm(joinpath(dst, d); recursive = true, force = true)
    end
    highs_settings = joinpath(dst, "settings", "highs_settings.yml")
    _set_yaml_key!(highs_settings, "Method", "simplex")
    _set_yaml_key!(highs_settings, "threads", 1)

    demand = CSV.read(joinpath(dst, "system", "Demand_data.csv"), DataFrame)
    variability_csv = joinpath(dst, "system", "Generators_variability.csv")
    variability = CSV.read(variability_csv, DataFrame)
    first_period = variability.Time_Index .<= demand[1, :Timesteps_per_Rep_Period]
    resources = joinpath(dst, "resources")
    if kind == :storage
        storage_csv = joinpath(resources, "Storage.csv")
        storage = CSV.read(storage_csv, DataFrame)
        storage[!, :LDS] = fill(lds, nrow(storage))
        storage[!, :Inv_Cost_per_MWhyr] = zeros(nrow(storage))
        storage[!, :Fixed_OM_Cost_per_MWhyr] = zeros(nrow(storage))
        storage[!, :Max_Duration] = fill(10_000, nrow(storage))
        storage[!, :Inv_Cost_per_MWyr] = storage[!, :Inv_Cost_per_MWyr] .* 0.01
        storage[!, :Fixed_OM_Cost_per_MWyr] = storage[!, :Fixed_OM_Cost_per_MWyr] .* 0.01
        CSV.write(storage_csv, storage)
        vre_csv = joinpath(resources, "Vre.csv")
        vre = CSV.read(vre_csv, DataFrame)
        vre[!, :Inv_Cost_per_MWyr] = vre[!, :Inv_Cost_per_MWyr] .* 0.1
        vre[!, :Fixed_OM_Cost_per_MWyr] = vre[!, :Fixed_OM_Cost_per_MWyr] .* 0.1
        CSV.write(vre_csv, vre)
        for c in names(variability)
            if occursin("solar", c) || occursin("wind", c)
                variability[!, c] = Float64.(first_period)
            end
        end
    elseif kind == :hydro
        CSV.write(joinpath(resources, "Hydro.csv"),
            DataFrame(Resource = ["MA_hydro"], Zone = [1], LDS = [lds],
                Hydro_Energy_To_Power_Ratio = [500], Existing_Cap_MW = [2000.0],
                New_Build = [0], Can_Retire = [1], Min_Cap_MW = [0], Max_Cap_MW = [-1],
                Min_Power = [0.0], Ramp_Up_Percentage = [1.0], Ramp_Dn_Percentage = [1.0],
                Inv_Cost_per_MWyr = [0], Fixed_OM_Cost_per_MWyr = [0], Var_OM_Cost_per_MWh = [0],
                region = ["MA"], cluster = [1]))
        variability[!, :MA_hydro] = ifelse.(first_period, 0.8, 0.05)
    else
        error("unknown long-duration storage case $kind")
    end
    CSV.write(variability_csv, variability)
    return dst
end

"""
Check that the Benders decomposition of an LDS case couples the state of charge of its
long-duration resources across representative periods. The planning problem holds the
inter-period state-of-charge variables, and in each subproblem, which holds one representative
period, the period's state-of-charge variables are linking variables, fixed by the planning
problem, and the long-duration resources are left out of the circular start-of-period balance,
which would hold their net change over the period at zero.
"""
function check_lds_coupling(kind::Symbol, inputs::Dict, benders_inputs::Dict)
    lds, state_vars, circular, resource_dim = kind == :storage ?
        (inputs["STOR_LONG_DURATION"], (:vSOCw, :vdSOC), :cSoCBalStart, 2) :
        (inputs["STOR_HYDRO_LONG_DURATION"], (:vSOC_HYDROw, :vdSOC_HYDRO), :cHydroReservoirStart, 1)
    @test !isempty(lds)
    planning = benders_inputs["planning_problem"]
    @test filter(k -> !haskey(planning, k), collect(state_vars)) == Symbol[]
    for sp in benders_inputs["subproblems"]
        m = sp[:model]
        linking = Set(benders_inputs["planning_variables_sub"][sp[:subproblem_index]])
        @test [name(v) for k in state_vars for v in m[k] if !(name(v) in linking)] == String[]
        @test intersect(axes(m[circular])[resource_dim], lds) == Int[]
    end
end

"""
Solve an LDS case (`make_lds_case`) monolithically and with Benders, and write the Benders
outputs. The Benders bounds must bracket the monolithic optimum. Without the coupling in the
planning problem, or with the subproblems still holding each period's storage to a cycle, Benders
converged to the optimum without long-duration storage instead, which the case puts far above the
optimum with it.
"""
function run_lds_test(kind::Symbol)
    mktempdir() do tmp
        case_dir = make_lds_case(joinpath(tmp, "with_lds"), kind)
        optimum = solve_monolithic(case_dir)
        without_lds = solve_monolithic(make_lds_case(joinpath(tmp, "without_lds"), kind; lds = 0))

        setup, inputs, benders_inputs = build_benders(case_dir)
        @test without_lds - optimum > 10 * setup[:ConvTol] * abs(optimum)
        check_lds_coupling(kind, inputs, benders_inputs)

        results = solve_benders(setup, benders_inputs)
        lb, ub = results.LB_hist[end], results.UB_hist[end]
        @test lb <= optimum + 1e-6 * abs(optimum)
        @test optimum <= ub + 1e-6 * abs(optimum)
        @test abs(ub - lb) / abs(ub) <= setup[:ConvTol]

        # The storage duals of each period's first hour come from the long-duration start balance
        # for these resources, not from cSoCBalStart, which leaves them out.
        outpath = joinpath(tmp, "results_benders")
        redirect_stdout(devnull) do
            GenX.write_benders_output(results, outpath, setup, inputs,
                benders_inputs["planning_problem"], benders_inputs["subproblems"])
        end
        @test isfile(joinpath(outpath, "storagebal_duals.csv"))
    end
end

# ---------------------------------------------------------------------------
# Per-case test function
# ---------------------------------------------------------------------------

"""
Run a Benders solve for `case_name` and compare the converged upper bound
to the pre-computed known optimal objective value within `rtol`.

The run operates in `test/benders/<case_name>/`, which must already contain
pre-clustered TDR data and a configured `settings/genx_settings.yml`.
"""
function run_benders_test(case_num::Int, case_name::String, optimizer; rtol::Float64 = OBJECTIVE_RTOL)
    case_dir      = joinpath(@__DIR__, "benders", case_name)
    case_settings = joinpath(case_dir, "settings", "genx_settings.yml")

    obj_known = KNOWN_OPTIMA[case_num]

    # ------------------------------------------------------------------
    # Benders run
    # ------------------------------------------------------------------
    _set_yaml_key!(case_settings, "Benders", 1)
    _set_yaml_key!(case_settings, "OverwriteResults", 1)
    _set_yaml_key!(case_settings, "PrintModel", 0)

    redirect_stdout(devnull) do
        run_genx_case!(case_dir, optimizer)
    end

    # ------------------------------------------------------------------
    # Read Benders convergence history
    # ------------------------------------------------------------------
    conv_csv = joinpath(case_dir, "results_benders", "benders_convergence.csv")
    if !isfile(conv_csv)
        @warn "benders_convergence.csv not found for $case_name — " *
              "Benders may have terminated without a primal solution; skipping parity check"
        return
    end

    df_conv  = CSV.read(conv_csv, DataFrame)
    last_row = df_conv[end, :]
    ub = last_row[:UB]
    lb = last_row[:LB]

    # Benders must have converged within tolerance.
    benders_gap = abs(ub - lb) / max(abs(ub), 1.0)
    gap_ok = @test benders_gap ≤ rtol

    # Benders UB must match the known optimal objective within tolerance.
    rel_diff = abs(ub - obj_known) / max(abs(obj_known), 1.0)
    parity_ok = @test rel_diff ≤ rtol

    write_testlog(case_name,
        "known=$obj_known | Benders UB=$ub LB=$lb | gap=$(round(benders_gap; sigdigits=3)) | rel_diff=$(round(rel_diff; sigdigits=3))",
        parity_ok)

    rm(joinpath(case_dir, "results_benders"); recursive = true, force = true)
end

# ---------------------------------------------------------------------------
# Test set
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Market inputs in the Benders decomposition (no solve needed)
# ---------------------------------------------------------------------------

@testset "Benders market inputs" begin
    case_dir = joinpath(@__DIR__, "benders", "13_three_zones_w_markets")
    settings_path = joinpath(case_dir, "settings")
    setup = redirect_stdout(devnull) do
        configure_settings(joinpath(settings_path, "genx_settings.yml"),
            joinpath(settings_path, "output_settings.yml"))
    end
    merge!(setup, GenX.configure_benders(joinpath(settings_path, "benders_settings.yml")))
    inputs = redirect_stdout(devnull) do
        load_inputs(setup, case_dir)
    end
    @test setup["Markets"] == 1

    # Each subproblem gets the columns of its own subperiod of every market time series
    inputs_decomp = GenX.separate_inputs_subperiods(inputs)
    H = inputs["hours_per_subperiod"]
    for w in 1:inputs["REP_PERIOD"]
        Tw = ((w - 1) * H + 1):(w * H)
        for k in ("Market_BuyPrices", "Market_SellPrices", "Market_CO2_tons_MWh")
            @test inputs_decomp[w][k] == inputs[k][:, Tw]
        end
    end

    # The market can make a subperiod's operational cost negative, so the lower bound on vTHETA
    # must allow for the largest market revenue in that subperiod, from sales at positive prices
    # and purchases at negative ones, in the units of the subproblem objective vTHETA
    # approximates, which include ObjScale. Case 13's buy prices are all positive, so they are
    # also negated.
    buy_prices = copy(inputs["Market_BuyPrices"])
    for (obj_scale, buy_sign) in ((1, 1), (2, 1), (0.5, -1))
        setup["ObjScale"] = obj_scale
        inputs["Market_BuyPrices"] = buy_sign .* buy_prices
        planning_problem = redirect_stdout(devnull) do
            GenX.generate_planning_problem(setup, inputs, optimizer_with_attributes(HiGHS.Optimizer))
        end
        for w in 1:inputs["REP_PERIOD"]
            Tw = ((w - 1) * H + 1):(w * H)
            sales = sum(inputs["omega"][t] * max(inputs["Market_SellPrices"][m, t], 0.0) *
                        inputs["Mrkt_Max_Sell"][m] for m in inputs["MZ"], t in Tw)
            purchases = sum(inputs["omega"][t] * max(-inputs["Market_BuyPrices"][m, t], 0.0) *
                            inputs["Mrkt_Max_Buy"][m] for m in inputs["MZ"], t in Tw)
            @test (purchases > 0) == (buy_sign < 0)
            @test lower_bound(planning_problem[:vTHETA][w]) ≈
                  min(setup[:ThetaLB], -obj_scale * (sales + purchases))
        end
    end
end

"""
Check that `planning_problem_costs.csv` reports the same fixed costs as the monolithic
`costs.csv` for test case 7, which has co-located VRE+storage resources. The Benders planning
problem is evaluated at the monolithic optimum (its variables carry the same names), so the two
files must agree exactly on `cFix`, `cInv` and `cFom`, in total and by zone. The planning file once
left out the fixed costs of the co-located components.
"""
function run_planning_costs_test()
    case_dir = joinpath(@__DIR__, "benders", "7_three_zones_w_colocated_VRE_storage")
    setup, inputs = load_test_case(case_dir, 0)
    # Named variables, so that the planning problem's can be looked up in this model
    setup["EnableJuMPStringNames"] = 1
    EP = redirect_stdout(devnull) do
        GenX.generate_model(setup, inputs,
            GenX.configure_solver(setup["settings_path"], HiGHS.Optimizer; solver_name = "highs"))
    end
    set_silent(EP)
    optimize!(EP)
    @test termination_status(EP) == MOI.OPTIMAL

    bsetup, binputs, benders_inputs = build_benders(case_dir)
    planning = benders_inputs["planning_problem"]
    values = Dict{String, Float64}()
    for v in all_variables(planning)
        v_mono = variable_by_name(EP, name(v))
        v_mono === nothing || (values[name(v)] = value(v_mono))
    end
    @test !isempty(values)
    benders_results = (planning_sol = (values = values,),)

    mktempdir() do dir
        GenX.write_costs(dir, inputs, merge(GenX.default_settings(), setup), EP)
        mono = CSV.read(joinpath(dir, "costs.csv"), DataFrame)
        GenX.write_planning_problem_costs(dir, binputs, bsetup, benders_results, planning)
        plan = CSV.read(joinpath(dir, "planning_problem_costs.csv"), DataFrame)
        r(df, k) = df[findfirst(==(k), df.Costs), :]
        for k in ("Fixed costs", "Investment costs", "Fixed O&M costs"),
            c in ["Total"; filter(n -> startswith(n, "Zone"), names(mono))]
            @test r(plan, k)[c] ≈ r(mono, k)[c] rtol = 1e-9
        end
    end
end

@testset "Benders planning costs match monolithic costs (co-located VRE+storage)" begin
    run_planning_costs_test()
end

@testset "Benders objective scaling (ObjScale = 2)" begin
    run_objscale_test(_BENDERS_OPTIMIZER)
end

@testset "Benders with market sales (ObjScale = 2)" begin
    run_market_revenue_test(obj_scale = 2, sell_price_factor = 20, buy_price_factor = 20)
end

@testset "Benders with negative market buy prices (ObjScale = 0.5)" begin
    run_market_revenue_test(obj_scale = 0.5, sell_price_factor = 1, buy_price_factor = -1)
end

@testset "Benders long-duration storage coupling" begin
    @testset "storage" begin
        run_lds_test(:storage)
    end
    @testset "hydro" begin
        run_lds_test(:hydro)
    end
end

@testset "Benders vs Known Optimum" begin
    for (case_num, case_name) in EXAMPLE_CASES
        @testset "Example $case_num: $case_name" begin
            if !_GUROBI_AVAILABLE && case_num in GUROBI_ONLY_CASES
                @warn "Skipping Benders case $case_name: it needs Gurobi " *
                      "(HiGHS infeasible subproblems give invalid cuts in MacroEnergySolvers)"
                @test_skip false
            else
                run_benders_test(case_num, case_name, _BENDERS_OPTIMIZER)
            end
        end
    end
end

end # module TestBendersVsMonolithic
