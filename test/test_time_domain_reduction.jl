module TestTDR

import GenX
import Test
import JLD2, Clustering
import DataFrames

include(joinpath(@__DIR__, "utilities.jl"))

# suppress printing
console_out = stdout
redirect_stdout(devnull)

test_folder = settings_path = "TDR"
TDR_Results_test = joinpath(test_folder, "TDR_results_test")

# Folder with true clustering results for LTS and non-LTS versions
TDR_Results_true = if VERSION == v"1.6.7"
    joinpath(test_folder, "TDR_results_true_LTS")
else
    joinpath(test_folder, "TDR_results_true")
end

# Remove test folder if it exists
if isdir(TDR_Results_test)
    rm(TDR_Results_test, recursive = true)
end

# Inputs for cluster_inputs function
genx_setup = Dict("TimeDomainReduction" => 1,
    "TimeDomainReductionFolder" => "TDR_results_test",
    "UCommit" => 2,
    "CapacityReserveMargin" => 1,
    "MinCapReq" => 1,
    "MaxCapReq" => 1,
    "EnergyShareRequirement" => 1,
    "CO2Cap" => 2)

settings = GenX.default_settings()
merge!(settings, genx_setup)

clustering_test = with_logger(ConsoleLogger(stderr, Logging.Warn)) do
    GenX.cluster_inputs(test_folder, settings_path, settings, random = false)["ClusterObject"]
end

# Load true clustering
clustering_true = JLD2.load(joinpath(TDR_Results_true, "clusters_true.jld2"))["ClusterObject"]

# Clustering validation
R = Clustering.randindex(clustering_test, clustering_true)
I = Clustering.mutualinfo(clustering_test, clustering_true)

# restore printing
redirect_stdout(console_out)

# test clusters
Test.@test round(R[1], digits = 1) == 1   # Adjusted Rand index should be equal to 1
Test.@test round(R[2], digits = 1) == 1   # Rand index should be equal to 1
Test.@test round(I, digits = 1) == 1      # Mutual information should be equal to 1

# test if output files are correct
for file in filter(endswith(".csv"), readdir(TDR_Results_true))
    Test.@test cmp_csv(joinpath(TDR_Results_test, file), joinpath(TDR_Results_true, file))
end

Test.@testset "Demand multiplier edge cases" begin
    # Two zones, two 2-hour periods; period 1 represents all 4 hours (weight 4).
    # Zone 2 only has demand in period 2, so the representative period holds none
    # of it: the multiplier must be 0 with a warning, not Inf (which made the
    # reduced demand NaN, see #863).
    input_data = DataFrames.DataFrame(Demand_MW_z1 = [1.0, 2.0, 3.0, 4.0],
        Demand_MW_z2 = [0.0, 0.0, 0.0, 5.0])
    cluster_output = DataFrames.DataFrame(Symbol(1) => [1.0, 2.0, 0.0, 0.0])
    demand_mults = Test.@test_logs (:warn, r"Demand_MW_z2") GenX.get_demand_multipliers(
        cluster_output,
        input_data,
        [1],
        [4.0],
        [:Demand_MW_z1, :Demand_MW_z2],
        2,
        [:Demand_MW_z1, :Demand_MW_z2, :GrpWeight],
        1,
        2)
    # Zone 1: original total 10, weighted representative total (4/2) * 3 = 6.
    Test.@test demand_mults[:Demand_MW_z1] ≈ 10 / 6
    Test.@test demand_mults[:Demand_MW_z2] == 0.0
    Test.@test all(isfinite, values(demand_mults))
end

Test.@testset "Zone with zero demand in every hour" begin
    # An all-zero demand column is constant, so it is removed before clustering.
    # Without extreme periods, the demand multipliers used to look it up anyway
    # and failed with "column name Demand_MW_z3 not found".
    case = mktempdir()
    cp(joinpath(@__DIR__, "..", "example_systems", "1_three_zones"), case; force = true)
    demand_file = joinpath(case, "system", "Demand_data.csv")
    demand = CSV.read(demand_file, DataFrames.DataFrame)
    demand.Demand_MW_z3 .= 0
    CSV.write(demand_file, demand)
    tdr_file = joinpath(case, "settings", "time_domain_reduction_settings.yml")
    tdr = read(tdr_file, String)
    for (old, new) in ("UseExtremePeriods: 1" => "UseExtremePeriods: 0",
        "IterativelyAddPeriods: 1" => "IterativelyAddPeriods: 0",
        "MinPeriods: 8" => "MinPeriods: 4")
        Test.@test occursin(old, tdr)
        tdr = replace(tdr, old => new)
    end
    write(tdr_file, tdr)

    tdr_settings = GenX.default_settings()
    merge!(tdr_settings,
        Dict("TimeDomainReduction" => 1, "TimeDomainReductionFolder" => "TDR_results"))
    redirect_stdout(devnull) do
        with_logger(ConsoleLogger(stderr, Logging.Error)) do
            GenX.cluster_inputs(case, joinpath(case, "settings"), tdr_settings,
                random = false)
        end
    end
    reduced = CSV.read(joinpath(case, "TDR_results", "Demand_data.csv"),
        DataFrames.DataFrame)
    Test.@test all(iszero, reduced.Demand_MW_z3)
    for z in 1:3
        Test.@test all(isfinite, reduced[!, "Demand_MW_z$z"])
    end
end

end # module TestTDR
