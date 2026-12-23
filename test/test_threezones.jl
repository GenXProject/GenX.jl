module TestThreeZones

using Test
using YAML

include(joinpath(@__DIR__, "utilities.jl"))

obj_true = 6960.20855
test_path = "three_zones"

# Define test inputs
genx_setup = Dict("NetworkExpansion" => 1,
    "Trans_Loss_Segments" => 1,
    "CO2Cap" => 2,
    "StorageLosses" => 1,
    "MinCapReq" => 1,
    "ParameterScale" => 1,
    "UCommit" => 2)

# Run the case and get the objective value and tolerance
EP, inputs, _ = redirect_stdout(devnull) do
    run_genx_case_testing(test_path, genx_setup)
end
obj_test = objective_value(EP)
optimal_tol_rel = get_attribute(EP, "ipm_optimality_tolerance")
optimal_tol = optimal_tol_rel * obj_test  # Convert to absolute tolerance

# Test the objective value
test_result = @test obj_test≈obj_true atol=optimal_tol

# Round objective value and tolerance. Write to test log.
obj_test = round_from_tol!(obj_test, optimal_tol)
optimal_tol = round_from_tol!(optimal_tol, optimal_tol)
write_testlog(test_path, obj_test, optimal_tol, test_result)

# ------------------------------------------------------------------------------------------------
# Integer generation builds
#
# Re-run the same three-zone system with DiscreteInvestments = 1. The MA and CT natural gas combined
# cycle resources carry Discrete_Build = 1 in Thermal.csv, so their vCAP (a count of 250 MW units,
# since they are unit-commitment resources) must be integral; the ME unit is left continuous.
# ------------------------------------------------------------------------------------------------

obj_true_int = 6960.595882

genx_setup_int = merge(copy(genx_setup), Dict("DiscreteInvestments" => 1))

EP_int, inputs_int, _ = @warn_error_logger run_genx_case_testing(test_path, genx_setup_int)
obj_test_int = objective_value(EP_int)

# This is a MILP, so the interior-point tolerance does not bound the objective gap. Use a fixed
# relative tolerance comfortably above the solver's MIP gap (1e-6).
optimal_tol_int = 1.0e-3 * abs(obj_true_int)

test_result_int = @test obj_test_int≈obj_true_int atol=optimal_tol_int

@test termination_status(EP_int) == JuMP.MOI.OPTIMAL

# Only the two flagged thermal resources are integer-constrained.
@test inputs_int["NEW_CAP_DISCRETE_BUILD"] == [1, 2]
@test is_integer(EP_int[:vCAP][1])
@test is_integer(EP_int[:vCAP][2])
@test !is_integer(EP_int[:vCAP][3])

# The integer path is only meaningful if those resources are actually built. Both should land on a
# strictly positive whole number of units.
for y in inputs_int["NEW_CAP_DISCRETE_BUILD"]
    cap = value(EP_int[:vCAP][y])
    @test cap > 0.5
    @test isapprox(cap, round(cap), atol = 1.0e-4)
end

obj_test_int = round_from_tol!(obj_test_int, optimal_tol_int)
optimal_tol_int = round_from_tol!(optimal_tol_int, optimal_tol_int)
write_testlog(test_path, obj_test_int, optimal_tol_int, test_result_int)

# In a single-stage run cTotal is written from the objective, not from the rows,
# so comparing the two tests that every objective term reached a row.
function test_costs_self_consistent(EP, inputs, setup)
    settings = GenX.default_settings()
    merge!(settings, setup)
    dir = mktempdir()
    redirect_stdout(devnull) do
        GenX.write_costs(dir, inputs, settings, EP)
    end
    df = CSV.read(joinpath(dir, "costs.csv"), DataFrame)
    rm(dir, recursive = true, force = true)

    # cGridConnection is a memo of part of cFix, and cInv and cFom split cFix,
    # so none of them is a separate term of cTotal.
    not_terms = ("Total cost", "Grid connection costs (memo)", "Investment costs", "Fixed O&M costs")
    total = df[df.Costs .== "Total cost", :Total][1]
    rows = sum(df[[c ∉ not_terms for c in df.Costs], :Total])
    @test total≈rows rtol=1e-10

    # rows carry their names, not the internal codes (cTotal, cFix, ...)
    @test !any(c -> occursin(r"^c[A-Z]", c), df.Costs)
    @test df.Costs[1] == "Total cost"

    # cInv and cFom add up to cFix, in total and in every zone
    row(k) = df[findfirst(==(k), df.Costs), :]
    for c in ["Total"; filter(n -> startswith(n, "Zone"), names(df))]
        @test row("Investment costs")[c] + row("Fixed O&M costs")[c]≈row("Fixed costs")[c] rtol=1e-12 atol=1e-9
    end
    # and the investment part is the annualized investment the model built
    scale2 = get(setup, "ParameterScale", 0) == 1 ? GenX.ModelScalingFactor^2 : 1.0
    inv = value(EP[:eTotalCInv])
    haskey(EP, :eTotalCInvEnergy) && (inv += value(EP[:eTotalCInvEnergy]))
    haskey(EP, :eTotalCInvCharge) && (inv += value(EP[:eTotalCInvCharge]))
    @test row("Investment costs").Total≈inv * scale2 rtol=1e-10 atol=1e-6

    zcols = filter(n -> startswith(n, "Zone"), names(df))
    for r in eachrow(df)
        r.Costs == "Total cost" && continue
        vals = [r[c] for c in zcols]
        any(ismissing, vals) && continue
        @test sum(vals)≈r.Total rtol=1e-12 atol=1e-9
    end
end

test_costs_self_consistent(EP, inputs, genx_setup)
test_costs_self_consistent(EP_int, inputs_int, genx_setup_int)

# Minimum and maximum capacity requirement slack is costed with the investment decisions, in
# fixed_cost_breakdown, while the other policy penalties are operational. The case above prices no
# slack, so check one that uses it, solved as a single model.
policies_slack_path = joinpath(@__DIR__, "benders", "4_three_zones_w_policies_slack")
policies_slack_setup = merge(GenX.default_settings(),
    YAML.load_file(joinpath(policies_slack_path, "settings", "genx_settings.yml")),
    Dict("Benders" => 0))
EP_slack, inputs_slack = redirect_stdout(devnull) do
    optimizer = configure_solver(joinpath(policies_slack_path, "settings"), HiGHS.Optimizer)
    inputs = load_inputs(policies_slack_setup, policies_slack_path)
    EP = generate_model(policies_slack_setup, inputs, optimizer)
    solve_model(EP, policies_slack_setup)
    return EP, inputs
end
@test value(EP_slack[:eTotalCMinCapSlack]) > 0
@test value(EP_slack[:eTotalCMaxCapSlack]) > 0
test_costs_self_consistent(EP_slack, inputs_slack, policies_slack_setup)

@testset "Operational reserves without unit commitment" begin
    settings = GenX.default_settings()
    settings["UCommit"] = 0
    settings["OperationalReserves"] = 1
    reserve_inputs = @warn_error_logger load_inputs(settings, test_path)
    @test reserve_inputs["COMMIT"] isa Vector{Int}
    @test isempty(reserve_inputs["COMMIT"])
    @test reserve_inputs["THERM_NO_COMMIT"] == reserve_inputs["THERM_ALL"]

    model = @warn_error_logger generate_model(settings, reserve_inputs,
        optimizer_with_attributes(HiGHS.Optimizer))
    @test length(model[:cRsvReq]) == reserve_inputs["T"]
end

end # module TestThreeZones
