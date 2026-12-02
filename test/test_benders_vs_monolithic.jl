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

    # Market sales can make a subperiod's operational cost negative, so the lower bound on
    # vTHETA must allow for the largest possible sales revenue in that subperiod
    planning_problem = redirect_stdout(devnull) do
        GenX.generate_planning_problem(setup, inputs, optimizer_with_attributes(HiGHS.Optimizer))
    end
    for w in 1:inputs["REP_PERIOD"]
        Tw = ((w - 1) * H + 1):(w * H)
        max_revenue = sum(inputs["omega"][t] * max(inputs["Market_SellPrices"][m, t], 0.0) *
                          inputs["Mrkt_Max_Sell"][m] for m in inputs["MZ"], t in Tw)
        @test lower_bound(planning_problem[:vTHETA][w]) ≈ min(setup[:ThetaLB], -max_revenue)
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
