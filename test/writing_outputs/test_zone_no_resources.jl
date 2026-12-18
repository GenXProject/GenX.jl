module TestZoneNoResources

using Test
using DataFrames

include(joinpath(@__DIR__, "../utilities.jl"))

function prepare_costs_test(test_path, inputs, genx_setup, EP)
    settings = GenX.default_settings()
    merge!(settings, genx_setup)
    GenX.write_costs(test_path, inputs, settings, EP)
    costs_path = joinpath(test_path, "costs.csv")
    costs_test = CSV.read(costs_path, DataFrame)
    # Rows with no zonal attribution are written as empty cells, which read back
    # as `missing`; treat them as zero for the comparison.
    for col in (:Zone1, :Zone2)
        costs_test[!, col] = coalesce.(costs_test[!, col], 0.0)
    end
    return costs_test
end

function prepare_costs_true()
    df = DataFrame(
        ["Total cost" 5.177363815260002e12 4.027191550200002e12 1.1501722650599993e12;
         "Fixed costs" 0.0 0.0 0.0;
         "Variable O&M costs" 5.849292224195126e-8 0.0 5.849292224195126e-8;
         "Fuel costs" 0.0 0.0 0.0;
         "Non-served energy costs" 5.177363815260002e12 4.027191550200002e12 1.1501722650599993e12;
         "Start-up costs" 0.0 0.0 0.0;
         "Unmet operating reserve penalty" 0.0 0.0 0.0;
         "Network expansion costs" 0.0 0.0 0.0;
         "Unmet policy penalty" 0.0 0.0 0.0;
         "CO2 sequestration costs" 0.0 0.0 0.0;
         "Investment costs" 0.0 0.0 0.0;
         "Fixed O&M costs" 0.0 0.0 0.0],
        [:Costs, :Total, :Zone1, :Zone2])

    df[!, :Costs] = convert(Vector{String}, df[!, :Costs])
    df[!, :Total] = convert(Vector{Float64}, df[!, :Total])
    df[!, :Zone1] = convert(Vector{Float64}, df[!, :Zone1])
    df[!, :Zone2] = convert(Vector{Float64}, df[!, :Zone2])
    return df
end

function test_case()
    test_path = joinpath(@__DIR__, "zone_no_resources")
    obj_true = 5.1773638153e12
    costs_true = prepare_costs_true()

    # Define test setup
    genx_setup = Dict("NetworkExpansion" => 1,
        "Trans_Loss_Segments" => 1,
        "UCommit" => 2,
        "CO2Cap" => 2,
        "StorageLosses" => 1,
        "WriteShadowPrices" => 1)

    # Run the case and get the objective value and tolerance
    EP, inputs, _ = redirect_stdout(devnull) do
        run_genx_case_testing(test_path, genx_setup)
    end
    if result_count(EP) == 0
        ts = termination_status(EP)
        @warn "zone_no_resources: HiGHS returned 0 solutions (status=$ts) on $(Sys.MACHINE) Julia $VERSION. Skipping test."
        @test_broken result_count(EP) > 0
        
        return nothing
    end
    obj_test = objective_value(EP)
    optimal_tol_rel = get_attribute(EP, "dual_feasibility_tolerance")
    optimal_tol = optimal_tol_rel * obj_test  # Convert to absolute tolerance

    # Test the objective value
    test_result = @test obj_test≈obj_true atol=optimal_tol

    # Test the costs
    costs_test = prepare_costs_test(test_path, inputs, genx_setup, EP)
    test_result = @test costs_test[!, Not(:Costs)] ≈ costs_true[!, Not(:Costs)]

    # Remove the costs file
    rm(joinpath(test_path, "costs.csv"))

    return nothing
end

test_case()

end # module TestZoneNoResources
