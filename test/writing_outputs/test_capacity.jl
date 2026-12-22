using GenX, HiGHS, JuMP, CSV, DataFrames, Test

@testset "Capacity output with and without duals" begin
    resource = GenX.Thermal(Dict(:id => 1, :zone => 1, :max_cap_mw => 2.5))
    inputs = Dict("RESOURCES" => [resource], "RESOURCE_NAMES" => ["thermal"],
        "NEW_CAP" => [1], "COMMIT" => Int[], "RET_CAP" => Int[], "RETROFIT_CAP" => Int[],
        "ALLAM_CYCLE_LOX" => Int[], "STOR_ASYMMETRIC" => Int[], "STOR_ALL" => Int[],
        "VRE_STOR" => Int[])
    setup = Dict("MultiStage" => 0, "ParameterScale" => 0, "UCommit" => 0,
        "WriteShadowPrices" => 0)

    for (integer_capacity, expected_capacity, expected_dual) in
        [(true, 2.0, 0.0), (false, 2.5, 3.0)]
        model = Model(HiGHS.Optimizer)
        set_silent(model)
        @variable(model, vCAP[1:1] >= 0)
        integer_capacity && set_integer(vCAP[1])
        @expression(model, eTotalCap[i in 1:1], vCAP[i])
        @constraint(model, cMaxCap[i in 1:1], eTotalCap[i] <= GenX.max_cap_mw(resource))
        @objective(model, Min, -3 * vCAP[1])
        optimize!(model)
        @test has_duals(model) == !integer_capacity

        mktempdir() do path
            GenX.write_capacity(path, inputs, setup, model)
            capacity = CSV.read(joinpath(path, "capacity.csv"), DataFrame; missingstring = "n/a")
            @test only(capacity.EndCap[capacity.Resource .== "thermal"]) ≈ expected_capacity
            @test only(capacity.CapacityConstraintDual[capacity.Resource .== "thermal"]) ≈ expected_dual
        end
    end
end
