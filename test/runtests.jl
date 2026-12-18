using GenX
using Test
using Logging

include("utilities.jl")

@testset "Expr manipulation" begin
    include("expression_manipulation_test.jl")
end

@testset "Resource loading" begin
    include("test_load_resource_data.jl")
end

@testset "Network loading" begin
    include("test_load_network_data.jl")
end

# Test GenX modules
@testset verbose=true "GenX modules" begin
    @testset "Three zones" begin
        include("test_threezones.jl")
    end

    @testset "TDR" begin
        include("test_time_domain_reduction.jl")
    end

    @testset "Markets" begin
        include("test_markets.jl")
    end

    @testset "Piecewise Fuel" begin
        include("test_piecewisefuel.jl")
    end

    @testset "VRE_STOR" begin
        include("test_VRE_storage.jl")
    end

    @testset "Electrolyzer" begin
        include("test_electrolyzer.jl")
    end

    @testset "Method of Morris" begin
        include("test_methodofmorris.jl")
    end

    @testset "Fusion" begin
        include("test_fusion.jl")
    end

    @testset "Multi Stage" begin
        include("test_multistage.jl")
    end

    @testset "Multi Stage analytical" begin
        include("test_multistage_analytical.jl")
    end

    @testset "DCOPF" begin
        include("test_DCOPF.jl")
    end

    @testset "DCOPF Network Expansion" begin
        include("test_DCOPF_expansion.jl")
    end

    @testset "Multi Stage discrete transmission" begin
        include("test_multistage_discrete_transmission.jl")
    end

    @testset "Asymmetric transmission" begin
        include("test_asymmetric_transmission.jl")
    end

    @testset "Multi Fuels" begin
        include("test_multifuels.jl")
    end

    @testset "Compute Conflicts" begin
        include("test_compute_conflicts.jl")
    end

    @testset "Retrofit" begin
        include("test_retrofit.jl")
    end
end

@testset "Benders decomposition" begin
    include("test_benders_vs_monolithic.jl")
    include("test_multistage_benders.jl")
end

# Test writing outputs
@testset "Writing outputs " begin
    for test_file in filter!(x -> endswith(x, ".jl"), readdir("writing_outputs"))
        include("writing_outputs/$test_file")
    end
end

# Remove temporary files
isdir(results_path) && rm(results_path, force = true, recursive = true)
