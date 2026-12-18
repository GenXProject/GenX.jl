module TestVREStor

using Test
include(joinpath(@__DIR__, "utilities.jl"))

# costs.csv splits cFix into cInv and cFom. Check that they add up, in total and
# in every zone, and that cInv is the investment the model built, including every
# co-located VRE+storage component.
function test_costs_inv_fom(EP, inputs, genx_setup)
    settings = GenX.default_settings()
    merge!(settings, genx_setup)
    df = mktempdir() do dir
        redirect_stdout(devnull) do
            GenX.write_costs(dir, inputs, settings, EP)
        end
        CSV.read(joinpath(dir, "costs.csv"), DataFrame)
    end
    row(k) = df[findfirst(==(k), df.Costs), :]
    for c in ["Total"; filter(n -> startswith(n, "Zone"), names(df))]
        @test row("Investment costs")[c] + row("Fixed O&M costs")[c]≈row("Fixed costs")[c] rtol=1e-12 atol=1e-9
    end
    inv_totals = [:eTotalCInv, :eTotalCInvEnergy, :eTotalCInvCharge,
        :eTotalCInvDC, :eTotalCInvSolar, :eTotalCInvWind, :eTotalCInvStor,
        :eTotalCInvElec, :eTotalCInvCharge_DC, :eTotalCInvDischarge_DC,
        :eTotalCInvCharge_AC, :eTotalCInvDischarge_AC]
    inv = sum(value(EP[k]) for k in inv_totals if haskey(EP, k))
    scale2 = genx_setup["ParameterScale"] == 1 ? GenX.ModelScalingFactor^2 : 1.0
    @test row("Investment costs").Total≈inv * scale2 rtol=1e-10
    # the cases build new co-located capacity, so the split is not trivially zero
    @test row("Investment costs").Total > 0
    @test row("Fixed O&M costs").Total > 0
end

function test_case(test_path, obj_true, genx_setup)
    # Run the case and get the objective value and tolerance
    EP, inputs, _ = redirect_stdout(devnull) do
        run_genx_case_testing(test_path, genx_setup)
    end
    obj_test = objective_value(EP)
    optimal_tol_rel = get_attribute(EP, "dual_feasibility_tolerance")
    optimal_tol = optimal_tol_rel * obj_test  # Convert to absolute tolerance

    # Test the objective value
    test_result = @test obj_test≈obj_true atol=optimal_tol

    # Round objective value and tolerance. Write to test log.
    obj_test = round_from_tol!(obj_test, optimal_tol)
    optimal_tol = round_from_tol!(optimal_tol, optimal_tol)
    write_testlog(test_path, obj_test, optimal_tol, test_result)

    test_costs_inv_fom(EP, inputs, genx_setup)

    return nothing
end

# Test cases (format: (test_path, obj_true))
test_cases = [("VRE_storage/solar_wind", 92376.060123),
    ("VRE_storage/solar", 106798.88706),
    ("VRE_storage/wind", 92376.275543)]

# Define test setup
genx_setup = Dict("NetworkExpansion" => 1,
    "UCommit" => 2,
    "CapacityReserveMargin" => 1,
    "MinCapReq" => 1,
    "MaxCapReq" => 1,
    "CO2Cap" => 1,
    "StorageLosses" => 1,
    "VirtualChargeDischargeCost" => 1,
    "ParameterScale" => 1)

# Run test cases
for (test_path, obj_true) in test_cases
    test_case(test_path, obj_true, genx_setup)
end

end # module TestVREStor
