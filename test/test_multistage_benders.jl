module TestMultiStageBenders

using Test
using GenX
using CSV, DataFrames
using YAML

include(joinpath(@__DIR__, "utilities.jl"))

# ConvTol of the multi-stage cases below. On test/multi_stage this is tight enough for Benders to land
# on the monolithic solution, so plans and cost rows can be compared directly.
const CONV_TOL = 1e-5

# Largest difference in any capacity between Benders and monolithic, in MW or MWh, out of about
# 24600 MW in total. At ConvTol 1e-3 the plans differ by about 21 MW, so this can fail.
const CAPACITY_ATOL = 1.0

# Largest difference in any cost row between Benders and monolithic, relative to the stage's cTotal.
const COST_RTOL = 1e-5

# Allowance for solver accuracy when requiring the monolithic optimum to lie between Benders' bounds.
const BOUND_RTOL = 1e-6

# Allowance for solver accuracy when Benders and a monolithic model are compared at the same plan,
# relative to the stage's total cost. There only the dispatch is solved, by the same LP solver, so
# the two agree to rounding; the allowance is far below the gaps ConvTol leaves, so that a plan
# costed differently by the two cannot pass for a convergence gap.
const SAME_PLAN_RTOL = 1e-6

const CAPACITY_COLUMNS = ["StartCap", "RetCap", "NewCap", "EndCap",
    "StartEnergyCap", "RetEnergyCap", "NewEnergyCap", "EndEnergyCap",
    "StartChargeCap", "RetChargeCap", "NewChargeCap", "EndChargeCap"]

const BENDERS_SETTINGS = joinpath(@__DIR__, "benders", "1_three_zones", "settings")

"""Copy the Benders and HiGHS settings shared by the cases below into `settings_path`."""
function copy_benders_settings(settings_path::AbstractString)
    for f in ("benders_settings.yml", "highs_benders_planning_settings.yml",
        "highs_benders_subprob_settings.yml")
        cp(joinpath(BENDERS_SETTINGS, f), joinpath(settings_path, f))
    end
end

"""
Make the monolithic solves of the case in `settings_path` use dual simplex on one thread, as the
Benders planning problem and subproblems do. With interior point and HiGHS.jl's default of half
the cores as threads on Windows, the Windows CI got no solution (`OTHER_ERROR`) for several of
these models, while the single-thread simplex solves of the Benders runs never failed there.
"""
function use_single_thread_simplex!(settings_path::AbstractString)
    highs_settings = joinpath(settings_path, "highs_settings.yml")
    YAML.write_file(highs_settings,
        merge(YAML.load_file(highs_settings), Dict("Method" => "simplex", "threads" => 1)))
end

"""
Lay out test/multi_stage (one zone; thermal, storage and VRE; three stages) as a full case, so that
it runs through `run_genx_case!`. CO2Cap is off: with a cap, the planning problem can give a
representative period a CO2 budget no dispatch can meet, and the Benders solver then takes the
infeasible subproblem's objective for an optimality cut.
"""
function make_multistage_case(dst::AbstractString; benders::Int, myopic::Int = 1)
    src = joinpath(@__DIR__, "multi_stage")
    settings_path = joinpath(dst, "settings")
    mkpath(settings_path)
    mkpath(joinpath(dst, "inputs"))
    for t in 1:3
        cp(joinpath(src, "inputs_p$t"), joinpath(dst, "inputs", "inputs_p$t"))
    end
    cp(joinpath(src, "highs_settings.yml"), joinpath(settings_path, "highs_settings.yml"))
    use_single_thread_simplex!(settings_path)
    copy_benders_settings(settings_path)
    benders_settings = joinpath(settings_path, "benders_settings.yml")
    YAML.write_file(benders_settings,
        merge(YAML.load_file(benders_settings), Dict("ConvTol" => CONV_TOL)))
    YAML.write_file(joinpath(settings_path, "genx_settings.yml"),
        Dict("Trans_Loss_Segments" => 1, "OperationalReserves" => 1, "CO2Cap" => 0,
            "StorageLosses" => 1, "ParameterScale" => 1, "UCommit" => 2, "MultiStage" => 1,
            "Benders" => benders, "OverwriteResults" => 1, "TimeDomainReduction" => 0))
    YAML.write_file(joinpath(settings_path, "multi_stage_settings.yml"),
        Dict("NumStages" => 3, "StageLengths" => [10, 10, 10], "DiscountRate" => 0.045,
            "ConvergenceTolerance" => 0.01, "Myopic" => myopic,
            "WriteIntermittentOutputs" => 0))
    return dst
end

"""
Lay out the single-stage case `src` as a two-stage case with the same inputs in each stage, adding
the multi-stage resource and network columns it lacks. `settings` are merged into its
genx_settings.yml. Returns the inputs folder of each stage.
"""
function make_two_stage_case(src::AbstractString, dst::AbstractString; settings::Dict = Dict())
    settings_path = joinpath(dst, "settings")
    mkpath(settings_path)
    cp(joinpath(src, "settings", "highs_settings.yml"), joinpath(settings_path, "highs_settings.yml"))
    use_single_thread_simplex!(settings_path)
    copy_benders_settings(settings_path)

    genx_settings = YAML.load_file(joinpath(src, "settings", "genx_settings.yml"))
    merge!(genx_settings, Dict("MultiStage" => 1, "Benders" => 1), settings)
    YAML.write_file(joinpath(settings_path, "genx_settings.yml"), genx_settings)
    YAML.write_file(joinpath(settings_path, "multi_stage_settings.yml"),
        Dict("NumStages" => 2, "StageLengths" => [10, 10], "DiscountRate" => 0.045,
            "ConvergenceTolerance" => 0.01, "Myopic" => 1, "WriteIntermittentOutputs" => 0))

    resources = String[]
    for f in filter(endswith(".csv"), readdir(joinpath(src, "resources")))
        append!(resources, CSV.read(joinpath(src, "resources", f), DataFrame).Resource)
    end
    template = joinpath(@__DIR__, "multi_stage", "cum_min_ret", "inputs_p1", "resources",
        "Resource_multistage_data.csv")
    multistage_data = DataFrame(Resource = resources)
    for col in setdiff(names(CSV.read(template, DataFrame)), ["Resource"])
        multistage_data[!, col] .= startswith(lowercase(col), "min_retired") ? 0.0 :
                                   occursin("wacc", lowercase(col)) ? 0.045 :
                                   col == "Lifetime" ? 30.0 : 20.0
    end

    stages = [joinpath(dst, "inputs", "inputs_p$t") for t in 1:2]
    for stage in stages
        mkpath(stage)
        for d in ("resources", "system", "policies")
            cp(joinpath(src, d), joinpath(stage, d))
        end
        CSV.write(joinpath(stage, "resources", "Resource_multistage_data.csv"), multistage_data)

        # Edit Network.csv as text, which leaves its header layout untouched.
        network = joinpath(stage, "system", "Network.csv")
        lines = readlines(network)
        header = split(lines[1], ',')
        i_flow = findfirst(==("Line_Max_Flow_MW"), header)
        i_line = findfirst(==("Network_Lines"), header)
        out = [lines[1] * ",Line_Max_Flow_Possible_MW,Capital_Recovery_Period"]
        for l in lines[2:end]
            fields = split(l, ',')
            push!(out, l * (isempty(strip(fields[i_line])) ? ",," : ",$(2 * parse(Float64, fields[i_flow])),30"))
        end
        write(network, join(out, '\n') * '\n')
    end
    return stages
end

"""
Lay out test/benders/7_three_zones_w_colocated_VRE_storage as a two-stage case
([`make_two_stage_case`](@ref)). One co-located storage resource is switched to asymmetric DC
charge and discharge, with DC discharge limits, and one stand-alone battery to asymmetric charge
and discharge, so that those components are built too. Not solved with Benders: this case does not
currently solve correctly under Benders with HiGHS.
"""
function make_vre_stor_multistage_case(dst::AbstractString)
    src = joinpath(@__DIR__, "benders", "7_three_zones_w_colocated_VRE_storage")
    for stage in make_two_stage_case(src, dst)
        vre_stor_csv = joinpath(stage, "resources", "Vre_stor.csv")
        vre_stor = CSV.read(vre_stor_csv, DataFrame)
        asym = findfirst(==("MA_storage_metalair_advanced"), vre_stor.Resource)
        vre_stor[asym, :STOR_DC_DISCHARGE] = 2
        vre_stor[asym, :STOR_DC_CHARGE] = 2
        vre_stor[asym, :Max_Cap_Discharge_DC_MW] = 1000
        vre_stor[asym, :Min_Cap_Discharge_DC_MW] = 1
        CSV.write(vre_stor_csv, vre_stor)

        storage_csv = joinpath(stage, "resources", "Storage.csv")
        storage = CSV.read(storage_csv, DataFrame)
        storage[findfirst(==("MA_battery"), storage.Resource), :Model] = 2
        storage[!, :Inv_Cost_Charge_per_MWyr] .= 10000.0
        storage[!, :Fixed_OM_Cost_Charge_per_MWyr] .= 2500.0
        CSV.write(storage_csv, storage)
    end
    return dst
end

"""
Lay out test/benders/13_three_zones_w_markets as a two-stage case ([`make_two_stage_case`](@ref)),
with `ObjScale: 2` and its market prices multiplied by `price_factor`. At 20 times the input
prices, market sales outweigh every operating cost, so every subproblem objective is negative and
the lower bound on `vTHETA` set for market sales is the one that holds, in units that include
`ObjScale`. CO2Cap is off, as in [`make_multistage_case`](@ref).
"""
function make_market_multistage_case(dst::AbstractString; price_factor::Real = 20)
    src = joinpath(@__DIR__, "benders", "13_three_zones_w_markets")
    for stage in make_two_stage_case(src, dst; settings = Dict("CO2Cap" => 0, "ObjScale" => 2))
        prices_csv = joinpath(stage, "system", "Market_price.csv")
        prices = CSV.read(prices_csv, DataFrame)
        for c in names(prices)[2:end]
            prices[!, c] = prices[!, c] .* price_factor
        end
        CSV.write(prices_csv, prices)
    end
    return dst
end

"""Read a multi-stage case's settings, following `run_genx_case_multistage_benders!`."""
function read_setup(case::AbstractString)
    settings_path = joinpath(case, "settings")
    setup = GenX.configure_settings(joinpath(settings_path, "genx_settings.yml"),
        joinpath(settings_path, "output_settings.yml"))
    merge!(setup, GenX.configure_benders(joinpath(settings_path, "benders_settings.yml")))
    setup["settings_path"] = settings_path
    setup["MultiStageSettingsDict"] = GenX.configure_settings_multistage(
        joinpath(settings_path, "multi_stage_settings.yml"))
    return setup
end

"""Load and configure every stage's inputs, following `run_genx_case_multistage_benders!`."""
function load_stage_inputs(case::AbstractString, setup::Dict)
    settings_d = setup["MultiStageSettingsDict"]
    inputs = Dict()
    redirect_stdout(devnull) do
        for t in 1:settings_d["NumStages"]
            settings_d["CurStage"] = t
            inputs[t] = GenX.configure_multi_stage_inputs(
                GenX.load_inputs(setup, joinpath(case, "inputs", "inputs_p$t")),
                settings_d, setup["NetworkExpansion"])
            GenX.compute_cumulative_min_retirements!(inputs, t)
        end
    end
    return inputs
end

"""Build (without solving) the planning problem and subproblems of a stage."""
function build_stage(setup::Dict, inputs::Dict, t::Int)
    setup["MultiStageSettingsDict"]["CurStage"] = t
    return redirect_stdout(devnull) do
        GenX.generate_benders_inputs(setup, inputs[t],
            GenX.separate_inputs_subperiods(inputs[t]), HiGHS.Optimizer)
    end
end

function build_last_stage(case::AbstractString)
    setup = read_setup(case)
    inputs = load_stage_inputs(case, setup)
    return build_stage(setup, inputs, setup["MultiStageSettingsDict"]["NumStages"])
end

"""
Settings, inputs, optimizer and stage-linking dictionaries for solving a case monolithically, stage
by stage. Variables are named, so that their values can be passed to the Benders carry-over
routines and matched with a Benders planning solution.
"""
function monolithic_stages_setup(case::AbstractString)
    setup = read_setup(case)
    setup["Benders"] = 0
    setup["EnableJuMPStringNames"] = 1
    inputs = load_stage_inputs(case, setup)
    optimizer = GenX.configure_solver(setup["settings_path"], HiGHS.Optimizer;
        solver_name = "highs")
    start_cap_d, cap_track_d = GenX.configure_ddp_dicts(setup, inputs[1])
    return (; setup, inputs, optimizer, start_cap_d, cap_track_d)
end

"""
Build stage `t` monolithically, starting where the solved model `previous` of stage `t - 1` ended,
as the myopic loop and the DDP do. `previous` is ignored for stage 1.
"""
function build_monolithic_stage(mono::NamedTuple, t::Int, previous)
    mono.setup["MultiStageSettingsDict"]["CurStage"] = t
    return redirect_stdout(devnull) do
        EP = GenX.generate_model(mono.setup, mono.inputs[t], mono.optimizer)
        if t > 1
            GenX.fix_initial_investments(previous, EP, mono.start_cap_d, mono.inputs[t])
            GenX.fix_capacity_tracking(previous, EP, mono.cap_track_d, t)
        end
        @objective(EP, Min, EP[:eObj])
        EP
    end
end

"""
Solve a myopic case monolithically, stage by stage, and return the solved models and the
stage-linking dictionaries.
"""
function solve_monolithic_stages(case::AbstractString)
    mono = monolithic_stages_setup(case)
    models = Dict()
    for t in 1:mono.setup["MultiStageSettingsDict"]["NumStages"]
        models[t] = build_monolithic_stage(mono, t, get(models, t - 1, nothing))
        redirect_stdout(devnull) do
            GenX.solve_model(models[t], mono.setup)
        end
    end
    return models, mono.start_cap_d, mono.cap_track_d
end

"""
Fix every planning variable of the monolithic stage model `EP` to its value in the Benders planning
solution `plan`, where its name carries `prefix` (the stage's, in perfect foresight), and solve.
Only the dispatch is left to optimize, so the objective is the cost of that plan. Two variables of
the planning problem have no counterpart in `EP`: vTHETA, the subproblem costs, and vZERO, which
stands for zero.
"""
function solve_at_plan!(EP::Model, plan::NamedTuple, setup::Dict; prefix::AbstractString = "")
    fixed, unmatched = 0, String[]
    for (n, x) in plan.values
        (startswith(n, prefix) && n != "vZERO" && !startswith(n, "vTHETA[")) || continue
        v = variable_by_name(EP, String(chopprefix(n, prefix)))
        if v === nothing
            push!(unmatched, n)
        else
            fix(v, x; force = true)
            fixed += 1
        end
    end
    # Every planning variable is also a variable of the monolithic model.
    @test isempty(unmatched)
    @test fixed > 0
    redirect_stdout(devnull) do
        GenX.solve_model(EP, setup)
    end
    @test termination_status(EP) == MOI.OPTIMAL
    return EP
end

"""
Write capacity.csv and the cost files of the solved monolithic stage model `EP` to `path`, the
files the Benders writer is compared with.
"""
function write_monolithic_stage(path::AbstractString, mono::NamedTuple, t::Int, EP::Model)
    mono.setup["MultiStageSettingsDict"]["CurStage"] = t
    mkpath(path)
    redirect_stdout(devnull) do
        GenX.write_capacity(path, mono.inputs[t], mono.setup, EP)
        GenX.write_costs(path, mono.inputs[t], mono.setup, EP)
    end
end

"""
Check that the Benders and monolithic outputs of one stage, written at the same plan, agree:
capacities to rounding, and every cost cell to solver accuracy.
"""
function check_same_plan_outputs(benders_path::AbstractString, monolithic_path::AbstractString)
    read_file(path, file) = CSV.read(joinpath(path, file), DataFrame)
    capacity_b = read_file(benders_path, "capacity.csv")
    capacity_m = read_file(monolithic_path, "capacity.csv")
    @test capacity_b.Resource == capacity_m.Resource
    for column in CAPACITY_COLUMNS
        @test maximum(abs.(capacity_b[!, column] .- capacity_m[!, column])) <= 1e-6
    end
    for file in ("costs.csv", "costs_undiscounted.csv")
        costs_b, costs_m = read_file(benders_path, file), read_file(monolithic_path, file)
        @test costs_b.Costs == costs_m.Costs
        @test names(costs_b) == names(costs_m)
        total = costs_m[costs_m.Costs .== "cTotal", :Total][1]
        for column in names(costs_m)[2:end]
            b, m = costs_b[!, column], costs_m[!, column]
            @test ismissing.(b) == ismissing.(m)
            @test maximum(abs.(coalesce.(b, 0.0) .- coalesce.(m, 0.0))) <= SAME_PLAN_RTOL * abs(total)
        end
    end
end

# The expression through which a model uses each existing-capacity variable.
const EXISTING_CAPACITY_EXPRESSIONS = Dict(
    "vEXISTINGCAP" => :eExistingCap, "vEXISTINGCAPENERGY" => :eExistingCapEnergy,
    "vEXISTINGCAPCHARGE" => :eExistingCapCharge, "vTRANSMAX" => :eTransMax,
    "vEXISTINGDCCAP" => :eExistingCapDC, "vEXISTINGSOLARCAP" => :eExistingCapSolar,
    "vEXISTINGWINDCAP" => :eExistingCapWind, "vEXISTINGCAPENERGY_VS" => :eExistingCapEnergy_VS,
    "vEXISTINGELECCAP" => :eExistingCapElec,
    "vEXISTINGCAPDISCHARGEDC" => :eExistingCapDischargeDC,
    "vEXISTINGCAPCHARGEDC" => :eExistingCapChargeDC,
    "vEXISTINGCAPDISCHARGEAC" => :eExistingCapDischargeAC,
    "vEXISTINGCAPCHARGEAC" => :eExistingCapChargeAC)

"""
Whether the existing-capacity constraint `c[key]` of a stage takes its right-hand side from the
previous stage, by the DDP's rule (`fix_initial_investments`): transmission lines always, resources
only if they can be built or retired (`linked_resources`). Stated here rather than taken from
GenX's `is_stage_linked`, so that the tests do not check that rule against itself.
"""
links_previous_stage(c::Symbol, key, linked_resources) =
    c == :cExistingTransCap || key[1] in linked_resources

"""
In a multi-stage run, every existing-capacity variable in a subproblem has to be fixed by the
planning problem, which holds the capacity carried over from the previous stage; otherwise it
would be a free decision of the subproblem. Linking is by name, so a name that drifts from the
planning problem's silently stops linking. The subproblem must also use the variable: an
expression that kept the input value would ignore the carried-over capacity.
"""
function check_existing_capacity_linking(case::AbstractString, expected_variables, expected_constraints)
    benders_inputs = build_last_stage(case)
    planning = benders_inputs["planning_problem"]
    linking = benders_inputs["planning_variables_sub"]

    for c in expected_constraints
        @test haskey(planning, c)
    end
    variable_family(n) = first(split(n, '['))
    for sp in benders_inputs["subproblems"]
        names_sub = name.(all_variables(sp[:model]))
        existing = filter(n -> startswith(n, "vEXISTING") || startswith(n, "vTRANSMAX"), names_sub)
        @test Set(variable_family.(existing)) == Set(expected_variables)
        @test issubset(existing, linking[sp[:subproblem_index]])
        for family in expected_variables
            v = sp[:model][Symbol(family)]
            e = sp[:model][EXISTING_CAPACITY_EXPRESSIONS[family]]
            @test all(isequal_canonical(AffExpr(0.0) + e[k], AffExpr(0.0) + v[k]) for k in keys(v))
        end
        # The constraints pinning existing capacity belong to the planning problem alone.
        for c in expected_constraints
            @test !haskey(sp[:model], c)
        end
    end
end

# Benders runs write to results_benders, monolithic runs to results.
results_folder(case) = joinpath(case, isdir(joinpath(case, "results_benders")) ? "results_benders" : "results")
stage_file(case, t, file) = joinpath(results_folder(case), "results_p$t", file)
read_stage(case, t, file) = CSV.read(stage_file(case, t, file), DataFrame)

function read_capacity(case, t)
    capacity = read_stage(case, t, "capacity.csv")
    return capacity[capacity.Resource .!= "Total", :]
end

@testset "Myopic multi-stage Benders" begin
    mktempdir() do tmp
        monolithic = make_multistage_case(joinpath(tmp, "monolithic"); benders = 0)
        benders = make_multistage_case(joinpath(tmp, "benders"); benders = 1)
        redirect_stdout(devnull) do
            run_genx_case!(monolithic, HiGHS.Optimizer)
            run_genx_case!(benders, HiGHS.Optimizer)
        end
        @test isdir(joinpath(benders, "results_benders"))
        @test !isdir(joinpath(benders, "results"))

        for t in 1:3
            convergence = read_stage(benders, t, "benders_convergence.csv")
            ub, lb = convergence[end, :UB], convergence[end, :LB]
            @test abs(ub - lb) / abs(lb) <= CONV_TOL
            @test read_stage(benders, t, "status.csv")[1, :Status] == "OPTIMAL"

            obj_monolithic = read_stage(monolithic, t, "status.csv")[1, :Objval]
            @test abs(ub - obj_monolithic) / obj_monolithic <= CONV_TOL

            # The same plan, resource by resource.
            capacity_m, capacity_b = read_capacity(monolithic, t), read_capacity(benders, t)
            @test capacity_b.Resource == capacity_m.Resource
            for column in CAPACITY_COLUMNS
                @test maximum(abs.(capacity_b[!, column] .- capacity_m[!, column])) <= CAPACITY_ATOL
            end

            # Same rows, basis and values as the monolithic cost files.
            for file in ("costs.csv", "costs_undiscounted.csv")
                costs_m = read_stage(monolithic, t, file)
                costs_b = read_stage(benders, t, file)
                @test costs_b.Costs == costs_m.Costs
                @test names(costs_b) == names(costs_m)
                total(c) = c[c.Costs .== "cTotal", :Total][1]
                @test maximum(abs.(costs_b.Total .- costs_m.Total)) <= COST_RTOL * total(costs_m)
                # cTotal is the sum of its component rows.
                rows = costs_b[costs_b.Costs .!= "cTotal", :Total]
                @test sum(skipmissing(rows)) ≈ total(costs_b) rtol = 1e-9
            end

            # Writers that write_outputs suppresses for multi-stage runs.
            @test !isfile(stage_file(benders, t, "prices.csv"))
            @test !isfile(stage_file(benders, t, "time_weights.csv"))
        end

        # The stages form one trajectory: each starts exactly where the previous one ended.
        @test read_capacity(benders, 1).StartCap == read_capacity(monolithic, 1).StartCap
        for t in 2:3
            previous, current = read_capacity(benders, t - 1), read_capacity(benders, t)
            @test current.StartCap ≈ previous.EndCap atol = 1e-6
            @test current.StartEnergyCap ≈ previous.EndEnergyCap atol = 1e-6
            @test current.StartChargeCap ≈ previous.EndChargeCap atol = 1e-6
        end

        # The summary files stack the stage files.
        for file in ("capacities_multi_stage.csv", "capacities_charge_multi_stage.csv",
            "capacities_energy_multi_stage.csv", "costs_multi_stage.csv",
            "costs_undiscounted_multi_stage.csv")
            @test isfile(joinpath(results_folder(benders), file))
        end
        summary = CSV.read(joinpath(results_folder(benders), "costs_multi_stage.csv"), DataFrame)
        @test summary.Costs == read_stage(benders, 1, "costs.csv").Costs
        for t in 1:3
            @test summary[!, "TotalCosts_p$t"] ≈ read_stage(benders, t, "costs.csv").Total
        end
    end
end

@testset "Myopic multi-stage Benders from the same starting capacities" begin
    # Each stage starts from the monolithic capacities of the previous stage, so Benders and the
    # monolithic model solve the identical problem at every stage, whatever plan Benders found
    # earlier. A valid run then brackets the monolithic optimum between its bounds.
    mktempdir() do tmp
        case = make_multistage_case(joinpath(tmp, "case"); benders = 1)
        models, start_cap_d, cap_track_d = solve_monolithic_stages(case)

        for conv_tol in (1e-3, CONV_TOL), t in 1:3
            setup = read_setup(case)
            setup[:ConvTol] = conv_tol
            inputs = load_stage_inputs(case, setup)
            benders_inputs = build_stage(setup, inputs, t)
            planning = benders_inputs["planning_problem"]
            if t > 1
                previous = models[t - 1]
                plan = (planning_cost = 0.0,
                    values = Dict(name(v) => value(v) for v in all_variables(previous)))
                GenX.carry_over_capacity_benders!(planning, previous, plan, start_cap_d, inputs[t])
                GenX.carry_over_capacity_tracking_benders!(planning, previous, plan, cap_track_d)
            end
            results = with_logger(ConsoleLogger(stderr, Logging.Error)) do
                GenX.MacroEnergySolvers.benders(planning, benders_inputs["subproblems"],
                    benders_inputs["planning_variables_sub"], setup)
            end

            obj = objective_value(models[t])
            lb, ub = results.LB_hist[end], results.UB_hist[end]
            @test abs(results.gap_hist[end]) <= conv_tol
            @test lb <= obj + BOUND_RTOL * abs(obj)
            @test obj <= ub + BOUND_RTOL * abs(obj)

            # Tight enough to land on the monolithic plan. At conv_tol = 1e-3 the plans can differ.
            if conv_tol == CONV_TOL
                resources = 1:inputs[t]["G"]
                capacity_b = [GenX.value_at_solution(results.planning_sol, planning[:eTotalCap][y])
                              for y in resources]
                capacity_m = [value(models[t][:eTotalCap][y]) for y in resources]
                @test maximum(abs.(capacity_b .- capacity_m)) * GenX.ModelScalingFactor <= CAPACITY_ATOL
            end
        end
    end
end

@testset "Existing capacities linked between stages" begin
    # Line and resource indices are separate ranges: a line is linked even when no resource that
    # can be built or retired shares its index.
    @test GenX.is_stage_linked(:cExistingTransCap, 5, Int[])
    @test GenX.is_stage_linked(:cExistingCap, 5, [5])
    @test !GenX.is_stage_linked(:cExistingCap, 5, [1, 2])
end

@testset "Myopic carry-over takes the plan Benders reported" begin
    # Benders reports the planning solution behind its best upper bound, which need not be the
    # planning problem's last solve. In the runs above the two coincide, so give the stage-1
    # planning problem a solution of its own, report a different plan, and check that stage 2
    # starts from the reported one.
    mktempdir() do tmp
        case = make_multistage_case(joinpath(tmp, "case"); benders = 1)
        setup = read_setup(case)
        inputs = load_stage_inputs(case, setup)
        start_cap_d, cap_track_d = GenX.configure_ddp_dicts(setup, inputs[1])
        previous = build_stage(setup, inputs, 1)["planning_problem"]
        current = build_stage(setup, inputs, 2)["planning_problem"]
        set_silent(previous)
        optimize!(previous)
        @test termination_status(previous) == MOI.OPTIMAL

        reported = Dict(name(v) => value(v) + 1.0 for v in all_variables(previous))
        plan = (planning_cost = 0.0, values = reported)
        at_plan(x) = value(v -> reported[name(v)], x)
        GenX.carry_over_capacity_benders!(current, previous, plan, start_cap_d, inputs[2])
        GenX.carry_over_capacity_tracking_benders!(current, previous, plan, cap_track_d)

        linked_resources = union(inputs[2]["RET_CAP"], inputs[2]["NEW_CAP"])
        carried = [(current[c][y], previous[e][y]) for (e, c) in start_cap_d
                   for y in keys(current[c]) if links_previous_stage(c, y, linked_resources)]
        @test !isempty(carried)
        for (con, end_cap) in carried
            @test normalized_rhs(con) ≈ at_plan(end_cap)
        end
        # Otherwise this test could not tell the reported plan from the last solve.
        @test any(!isapprox(at_plan(end_cap), value(end_cap)) for (_, end_cap) in carried)

        for (v, c) in cap_track_d
            rv, rc = Symbol("vRET", string(v)[2:end]), Symbol("cRet", string(c)[2:end])
            for (tv, tc) in ((v, c), (rv, rc)), k in keys(current[tc])
                y, p = k[1], k[2]
                @test normalized_rhs(current[tc][y, p]) ≈ reported[name(previous[tv][y, p])]
            end
        end
    end
end

"""
Run the myopic case `case` with Benders, stage by stage as `run_myopic_multistage_benders` does,
writing to `outpath`. Fix each monolithic stage to the plan Benders reported, starting where the
previous stage's plan ended, and solve it. Only the dispatch is left to optimize, in one model
instead of one per representative period, so Benders' upper bound and output files must equal the
monolithic ones up to the LP solver's accuracy, at any plan.
"""
function check_myopic_at_own_plan(case::AbstractString, outpath::AbstractString; conv_tol::Real)
    setup = read_setup(case)
    setup[:ConvTol] = conv_tol
    inputs = load_stage_inputs(case, setup)
    start_cap_d, cap_track_d = GenX.configure_ddp_dicts(setup, inputs[1])
    mono = monolithic_stages_setup(case)

    planning_prev, plan_prev, EP_prev = nothing, nothing, nothing
    subproblem_objectives = Vector{Float64}[]
    for t in 1:setup["MultiStageSettingsDict"]["NumStages"]
        benders_inputs = build_stage(setup, inputs, t)
        planning, subproblems = benders_inputs["planning_problem"], benders_inputs["subproblems"]
        if t > 1
            GenX.carry_over_capacity_benders!(planning, planning_prev, plan_prev, start_cap_d,
                inputs[t])
            GenX.carry_over_capacity_tracking_benders!(planning, planning_prev, plan_prev,
                cap_track_d)
        end
        results = with_logger(ConsoleLogger(stderr, Logging.Error)) do
            GenX.MacroEnergySolvers.benders(planning, subproblems,
                benders_inputs["planning_variables_sub"], setup)
        end
        subop_sol = GenX.MacroEnergySolvers.solve_subproblems(subproblems, results.planning_sol, true)
        results = (; results..., subop_sol = subop_sol)
        push!(subproblem_objectives, [subop_sol[w].op_cost for w in sort(collect(keys(subop_sol)))])
        # The lower bound stays below the upper bound: a bound on vTHETA that cut off subproblem
        # objectives would push it above.
        lb, ub = results.LB_hist[end], results.UB_hist[end]
        @test lb <= ub + BOUND_RTOL * abs(ub)
        @test ub - lb <= conv_tol * abs(ub)
        benders_out = joinpath(outpath, "benders", "results_p$t")
        redirect_stdout(devnull) do
            GenX.write_benders_output(results, benders_out, setup, inputs[t], planning, subproblems)
        end
        GenX.release_subproblems!(subproblems)

        EP = solve_at_plan!(build_monolithic_stage(mono, t, EP_prev), results.planning_sol,
            mono.setup)
        # Nothing to compare without a solution.
        has_values(EP) || break
        @test abs(mono.setup["ObjScale"] * objective_value(EP) - ub) <= SAME_PLAN_RTOL * abs(ub)
        monolithic_out = joinpath(outpath, "monolithic", "results_p$t")
        write_monolithic_stage(monolithic_out, mono, t, EP)
        check_same_plan_outputs(benders_out, monolithic_out)

        planning_prev, plan_prev, EP_prev = planning, results.planning_sol, EP
    end
    return subproblem_objectives
end

@testset "Myopic multi-stage Benders at its own plan" begin
    # ConvTol is loose, so the plan need not be the monolithic optimum.
    mktempdir() do tmp
        case = make_multistage_case(joinpath(tmp, "case"); benders = 1)
        check_myopic_at_own_plan(case, tmp; conv_tol = 1e-3)
    end
end

@testset "Myopic multi-stage Benders with market sales at its own plan" begin
    mktempdir() do tmp
        case = make_market_multistage_case(joinpath(tmp, "case"))
        subproblem_objectives = check_myopic_at_own_plan(case, tmp; conv_tol = 1e-3)
        # The case the market bound on vTHETA has to allow for.
        @test length(subproblem_objectives) == 2
        @test all(all(<(0), objectives) for objectives in subproblem_objectives)
        for t in 1:2
            costs = CSV.read(joinpath(tmp, "benders", "results_p$t", "costs.csv"), DataFrame)
            @test "cMarketSales" in costs.Costs
        end
    end
end

# The existing-capacity variables, and the constraints that pin them, of make_vre_stor_multistage_case.
const VRE_STOR_EXISTING_VARIABLES = ["vEXISTINGCAP", "vEXISTINGCAPENERGY", "vEXISTINGCAPCHARGE",
    "vTRANSMAX", "vEXISTINGDCCAP", "vEXISTINGSOLARCAP", "vEXISTINGWINDCAP", "vEXISTINGCAPENERGY_VS",
    "vEXISTINGCAPDISCHARGEDC", "vEXISTINGCAPCHARGEDC"]
const VRE_STOR_EXISTING_CONSTRAINTS = [:cExistingCap, :cExistingCapEnergy, :cExistingCapCharge,
    :cExistingTransCap, :cExistingCapDC, :cExistingCapSolar, :cExistingCapWind,
    :cExistingCapEnergy_VS, :cExistingCapDischargeDC, :cExistingCapChargeDC]

@testset "Multi-stage Benders linking variables" begin
    mktempdir() do tmp
        @testset "thermal, storage and VRE" begin
            check_existing_capacity_linking(
                make_multistage_case(joinpath(tmp, "multi_stage"); benders = 1),
                ["vEXISTINGCAP", "vEXISTINGCAPENERGY"],
                [:cExistingCap, :cExistingCapEnergy])
        end
        @testset "co-located VRE-STOR and transmission" begin
            check_existing_capacity_linking(
                make_vre_stor_multistage_case(joinpath(tmp, "vre_stor")),
                VRE_STOR_EXISTING_VARIABLES, VRE_STOR_EXISTING_CONSTRAINTS)
        end
    end
end

@testset "Starting energy capacity of co-located storage in capacity.csv" begin
    # From stage 2 on, a stage starts from the capacities carried over from the previous stage, not
    # from its inputs. Give each co-located storage resource of stage 2 a starting energy capacity
    # that differs from its input, and check that capacity.csv reports it: for Benders from the plan
    # it is given, and for a monolithic stage from its solution.
    mktempdir() do tmp
        case = make_vre_stor_multistage_case(joinpath(tmp, "vre_stor"))

        setup = read_setup(case)
        inputs = load_stage_inputs(case, setup)
        storage = inputs[2]["VS_STOR"]
        @test !isempty(storage)
        starting = Dict(y => 0.5 + 0.1 * k for (k, y) in enumerate(storage))
        @test all(starting[y] != GenX.existing_cap_mwh(inputs[2]["RESOURCES"][y]) for y in storage)

        planning = build_stage(setup, inputs, 2)["planning_problem"]
        values = Dict(name(v) => 0.0 for v in all_variables(planning))
        for y in storage
            values[name(planning[:vEXISTINGCAPENERGY_VS][y])] = starting[y]
        end
        benders_path = mkpath(joinpath(tmp, "benders"))
        redirect_stdout(devnull) do
            GenX.write_capacity_benders(benders_path, inputs[2], setup, planning,
                (planning_cost = 0.0, values = values))
        end

        # The same starting capacities, as the DDP would carry them over, in a monolithic stage.
        setup = read_setup(case)
        setup["Benders"] = 0
        inputs = load_stage_inputs(case, setup)
        setup["MultiStageSettingsDict"]["CurStage"] = 2
        optimizer = GenX.configure_solver(setup["settings_path"], HiGHS.Optimizer;
            solver_name = "highs")
        monolithic = redirect_stdout(devnull) do
            EP = GenX.generate_model(setup, inputs[2], optimizer)
            for y in storage
                set_normalized_rhs(EP[:cExistingCapEnergy_VS][y], starting[y])
            end
            @objective(EP, Min, EP[:eObj])
            GenX.solve_model(EP, setup)
            return EP
        end
        @test termination_status(monolithic) == MOI.OPTIMAL
        monolithic_path = mkpath(joinpath(tmp, "monolithic"))
        redirect_stdout(devnull) do
            GenX.write_capacity(monolithic_path, inputs[2], setup, monolithic)
        end

        scale = setup["ParameterScale"] == 1 ? GenX.ModelScalingFactor : 1.0
        for path in (benders_path, monolithic_path)
            capacity = CSV.read(joinpath(path, "capacity.csv"), DataFrame)
            for y in storage
                row = findfirst(==(inputs[2]["RESOURCE_NAMES"][y]), capacity.Resource)
                @test capacity[row, :StartEnergyCap] ≈ starting[y] * scale
            end
        end
    end
end

"""Make the first thermal resource in `resources` one that can be neither built nor retired."""
function fix_first_thermal!(resources::AbstractString)
    thermal_csv = joinpath(resources, "Thermal.csv")
    thermal = CSV.read(thermal_csv, DataFrame)
    thermal[1, :New_Build] = 0
    thermal[1, :Can_Retire] = 0
    CSV.write(thermal_csv, thermal)
end

@testset "Benders planning problem with a resource that can be neither built nor retired" begin
    mktempdir() do tmp
        # Single stage: that resource's total capacity is a constant.
        single = joinpath(tmp, "single")
        cp(joinpath(@__DIR__, "benders", "1_three_zones"), single)
        for d in ("results", "results_benders")
            rm(joinpath(single, d); recursive = true, force = true)
        end
        fix_first_thermal!(joinpath(single, "resources"))
        settings_path = joinpath(single, "settings")
        setup = GenX.configure_settings(joinpath(settings_path, "genx_settings.yml"),
            joinpath(settings_path, "output_settings.yml"))
        merge!(setup, GenX.configure_benders(joinpath(settings_path, "benders_settings.yml")))
        setup["settings_path"] = settings_path
        setup["Benders"] = 1
        planning, _ = redirect_stdout(devnull) do
            GenX.init_planning_problem(setup, GenX.load_inputs(setup, single), HiGHS.Optimizer)
        end
        @test planning[:eTotalCap][1] isa Number

        # Multi-stage: it is the existing-capacity variable alone, and is still registered.
        multi = make_multistage_case(joinpath(tmp, "multi"); benders = 1)
        for t in 1:3
            fix_first_thermal!(joinpath(multi, "inputs", "inputs_p$t", "resources"))
        end
        planning = build_last_stage(multi)["planning_problem"]
        @test planning[:eTotalCap][1] isa VariableRef
        @test planning[:vEXISTINGCAP][1] in values(planning[:eAvailableCapacity])
    end
end

@testset "Multi-stage Benders settings guards" begin
    mktempdir() do tmp
        foresight = make_multistage_case(joinpath(tmp, "foresight"); benders = 1, myopic = 0)
        @test_throws r"not yet available for perfect-foresight" redirect_stdout(devnull) do
            run_genx_case!(foresight, HiGHS.Optimizer)
        end

        staged = make_multistage_case(joinpath(tmp, "staged"); benders = 1)
        benders_settings = joinpath(staged, "settings", "benders_settings.yml")
        settings = YAML.load_file(benders_settings)
        settings["LPDCOPFHotstart"] = true
        YAML.write_file(benders_settings, settings)
        @test_throws r"LPDCOPFHotstart is not supported for multi-stage runs" redirect_stdout(devnull) do
            run_genx_case!(staged, HiGHS.Optimizer)
        end
    end
end

@testset "Benders convergence reporting" begin
    # Bounds that have met can leave a tiny negative gap; a large one means the bounds are invalid.
    conv_tol = 1e-3
    @test GenX.benders_stage_converged(5e-4, conv_tol)
    @test GenX.benders_stage_converged(-2.4e-10, conv_tol)
    @test !GenX.benders_stage_converged(2e-3, conv_tol)
    @test !GenX.benders_stage_converged(-0.965, conv_tol)

    # A stage that never found a feasible plan has nothing to carry forward.
    @test GenX.assert_benders_stage_has_plan([Inf, 3820.3], 1) === nothing
    @test_throws ErrorException GenX.assert_benders_stage_has_plan([Inf, Inf], 3)
    @test_throws ErrorException GenX.assert_benders_stage_has_plan(Float64[], 1)

    setup = Dict{Any, Any}(:ConvTol => conv_tol, :MaxCpuTime => 1000, :MaxIter => 50)
    status_for(gap) = mktempdir() do tmp
        GenX.write_status_benders(tmp, Dict(), setup,
            (LB_hist = [100.0], UB_hist = [100.0 * (1 + gap)], gap_hist = [gap], cpu_time = [1.0]))
        return CSV.read(joinpath(tmp, "status.csv"), DataFrame)[1, :Status]
    end
    @test status_for(5e-4) == "OPTIMAL"
    @test status_for(-2.4e-10) == "OPTIMAL"
    @test status_for(-0.965) != "OPTIMAL"
end

end # module TestMultiStageBenders
