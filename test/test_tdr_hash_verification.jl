module TestTDRHashVerification

import GenX
import Test
import YAML
import SHA
import CSV, DataFrames
using Logging

const TDR_CASE = joinpath(@__DIR__, "TDR")
const MULTISTAGE_CASE = joinpath(@__DIR__, "..", "example_systems",
    "6_three_zones_w_multistage")
const HASH_FILE = "tdr_input_hashes.yml"

# Run `f` with printing and info messages suppressed
quiet(f) = redirect_stdout(devnull) do
    with_logger(f, ConsoleLogger(stderr, Logging.Warn))
end

append_to_file(path, text = "\n") = open(io -> write(io, text), path, "a")

# Copy the single-stage TDR test case (with its TDR settings) to `dir`, without any clustered files
function copy_tdr_case(dir)
    for folder in ("system", "resources", "policies")
        cp(joinpath(TDR_CASE, folder), joinpath(dir, folder))
    end
    cp(joinpath(TDR_CASE, "time_domain_reduction_settings.yml"),
        joinpath(dir, "time_domain_reduction_settings.yml"))
    return dir
end

function tdr_case_setup()
    setup = GenX.default_settings()
    merge!(setup,
        Dict("TimeDomainReduction" => 1,
            "TimeDomainReductionFolder" => "TDR_Results",
            "UCommit" => 2,
            "CapacityReserveMargin" => 1,
            "MinCapReq" => 1,
            "MaxCapReq" => 1,
            "EnergyShareRequirement" => 1,
            "CO2Cap" => 2))
    return setup
end

Test.@testset "compute_file_hash" begin
    demand_file = joinpath(TDR_CASE, "system", "Demand_data.csv")
    hash = GenX.compute_file_hash(demand_file)
    Test.@test hash == bytes2hex(SHA.sha256(read(demand_file)))
    Test.@test length(hash) == 64
    Test.@test isnothing(GenX.compute_file_hash(joinpath(TDR_CASE, "missing.csv")))
end

Test.@testset "tdr_input_files" begin
    mktempdir() do dir
        case = copy_tdr_case(dir)
        system_path = joinpath(case, "system")
        files = GenX.tdr_input_files(system_path, case)
        Test.@test sort!(collect(keys(files))) == ["Demand_data.csv",
            "Fuels_data.csv",
            "Generators_variability.csv",
            "time_domain_reduction_settings.yml"]
        Test.@test files["Demand_data.csv"] == joinpath(system_path, "Demand_data.csv")
        # Optional time series are included when they are present
        cp(joinpath(@__DIR__, "markets", "system", "Market_price.csv"),
            joinpath(system_path, "Market_price.csv"))
        Test.@test haskey(GenX.tdr_input_files(system_path, case), "Market_price.csv")
        # Files that TDR does not read are not
        Test.@test !haskey(files, "Operational_reserves.csv")
    end
end

Test.@testset "save and load hash file" begin
    mktempdir() do dir
        hashes = Dict("Demand_data.csv" => "abc", "Fuels_data.csv" => "def")
        tdr_path = joinpath(dir, "TDR_Results")
        path = GenX.save_tdr_hash_file(tdr_path, hashes)
        Test.@test path == joinpath(tdr_path, HASH_FILE)
        Test.@test GenX.load_tdr_hash_file(tdr_path) == hashes

        # Missing, malformed or unreadable hash files are treated as no record
        Test.@test isnothing(GenX.load_tdr_hash_file(joinpath(dir, "missing")))
        write(path, "created_at: today\n")
        Test.@test isnothing(Test.@test_logs (:warn,) GenX.load_tdr_hash_file(tdr_path))
        write(path, "file_hashes: [unclosed\n")
        Test.@test isnothing(Test.@test_logs (:warn,) GenX.load_tdr_hash_file(tdr_path))
    end
end

Test.@testset "changed_tdr_inputs" begin
    mktempdir() do dir
        case = copy_tdr_case(dir)
        setup = tdr_case_setup()
        system_path = joinpath(case, "system")

        Test.@test isnothing(GenX.changed_tdr_inputs(case, case, setup))
        GenX.write_tdr_input_hashes(case, case, setup)
        Test.@test GenX.changed_tdr_inputs(case, case, setup) == String[]

        # A changed file is reported, and the report clears when its content is restored
        fuels_file = joinpath(system_path, "Fuels_data.csv")
        original = read(fuels_file)
        append_to_file(fuels_file)
        Test.@test GenX.changed_tdr_inputs(case, case, setup) == ["Fuels_data.csv"]
        write(fuels_file, original)
        Test.@test GenX.changed_tdr_inputs(case, case, setup) == String[]

        # Added and removed files are reported
        cp(joinpath(@__DIR__, "markets", "system", "Market_price.csv"),
            joinpath(system_path, "Market_price.csv"))
        rm(joinpath(case, "time_domain_reduction_settings.yml"))
        Test.@test GenX.changed_tdr_inputs(case, case, setup) ==
                   ["Market_price.csv", "time_domain_reduction_settings.yml"]
    end
end

Test.@testset "Single-stage reuse of time domain reduced files" begin
    mktempdir() do dir
        case = copy_tdr_case(dir)
        setup = tdr_case_setup()
        reuse() = quiet(() -> GenX.reuse_time_domain_reduced_files(case, case, setup))
        cluster() = quiet(() -> GenX.cluster_inputs(case, case, setup, random = false))
        tdr_path = joinpath(case, setup["TimeDomainReductionFolder"])

        Test.@test !reuse()                                  # not clustered yet
        cluster()
        Test.@test isfile(joinpath(tdr_path, HASH_FILE))
        Test.@test reuse()

        append_to_file(joinpath(case, "system", "Fuels_data.csv"))
        Test.@test !reuse()                                  # time series changed
        cluster()
        Test.@test reuse()                                   # hashes updated

        append_to_file(joinpath(case, "time_domain_reduction_settings.yml"),
            "\n# changed\n")
        Test.@test !reuse()                                  # TDR settings changed
        cluster()
        Test.@test reuse()

        rm(joinpath(tdr_path, HASH_FILE))
        Test.@test !reuse()                                  # no record of the inputs
    end
end

Test.@testset "Clustering again reads the changed inputs, not the old reduced files" begin
    # The time domain reduced files of the first clustering are still in place when the
    # inputs change and are clustered again: they must not be read as the inputs.
    mktempdir() do dir
        case = copy_tdr_case(dir)
        setup = tdr_case_setup()
        cluster() = quiet(() -> GenX.cluster_inputs(case, case, setup, random = false))
        tdr_path = joinpath(case, setup["TimeDomainReductionFolder"])
        read_tdr(file) = CSV.read(joinpath(tdr_path, file), DataFrames.DataFrame)

        cluster()
        demand_before = read_tdr("Demand_data.csv")
        period_map_before = read_tdr("Period_map.csv")

        # Doubling every demand column leaves the standardized profiles, and so the
        # clustering, unchanged: only the reduced demand doubles.
        demand_file = joinpath(case, "system", "Demand_data.csv")
        demand = CSV.read(demand_file, DataFrames.DataFrame)
        demand_columns = names(demand, r"^Demand_MW_z")
        Test.@test !isempty(demand_columns)
        for column in demand_columns
            demand[!, column] .*= 2
        end
        CSV.write(demand_file, demand)
        Test.@test !quiet(() -> GenX.reuse_time_domain_reduced_files(case, case, setup))
        cluster()

        # Every period of the full time series is mapped, not only the earlier representatives
        Test.@test read_tdr("Period_map.csv") == period_map_before
        demand_after = read_tdr("Demand_data.csv")
        for column in demand_columns
            after, before = demand_after[!, column], demand_before[!, column]
            Test.@test length(after) == length(before) && after ≈ 2 .* before
        end
    end
end

Test.@testset "Multi-stage reuse of time domain reduced files (MultiStageConcatenate = $concatenate)" for concatenate in (0, 1)
    mktempdir() do dir
        case = joinpath(dir, "case")
        cp(MULTISTAGE_CASE, case)
        settings_path = GenX.get_settings_path(case)
        tdr_settings_file = joinpath(settings_path, "time_domain_reduction_settings.yml")
        tdr_settings = YAML.load_file(tdr_settings_file)
        tdr_settings["MultiStageConcatenate"] = concatenate
        YAML.write_file(tdr_settings_file, tdr_settings)

        setup = quiet() do
            GenX.configure_settings(joinpath(settings_path, "genx_settings.yml"),
                joinpath(settings_path, "output_settings.yml"))
        end
        setup["MultiStageSettingsDict"] = GenX.configure_settings_multistage(joinpath(settings_path,
            "multi_stage_settings.yml"))
        num_stages = setup["MultiStageSettingsDict"]["NumStages"]
        stage_path(t) = joinpath(case, "inputs", "inputs_p$t")
        reuse() = quiet(() -> GenX.reuse_time_domain_reduced_files(case, settings_path, setup))
        cluster() = quiet() do
            if concatenate == 1
                GenX.cluster_inputs(case, settings_path, setup)
            else
                for t in 1:num_stages
                    GenX.cluster_inputs(case, settings_path, setup, t)
                end
            end
        end

        Test.@test num_stages > 1
        Test.@test !reuse()
        cluster()
        for t in 1:num_stages
            Test.@test isfile(joinpath(stage_path(t), setup["TimeDomainReductionFolder"],
                HASH_FILE))
        end
        Test.@test reuse()

        # A change to any stage, not only the first, requires clustering again
        demand_file = joinpath(stage_path(num_stages), "system", "Demand_data.csv")
        original = read(demand_file)
        append_to_file(demand_file)
        Test.@test !reuse()
        write(demand_file, original)
        Test.@test reuse()

        rm(joinpath(stage_path(num_stages), setup["TimeDomainReductionFolder"], HASH_FILE))
        Test.@test !reuse()
    end
end

end # module TestTDRHashVerification
