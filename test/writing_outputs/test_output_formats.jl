module TestOutputFormats

# End to end: solve a small case with time domain reduction once, write its outputs as
# CSV, Parquet and DuckDB, and check that the three agree.

using Test
using DataFrames
using GenX
using HiGHS
using JuMP
using Logging

const CSV = GenX.CSV

# The three_zones test case, set up as a TDR case: its system folder already holds
# 5 representative days. WeightTotal leaves 10 hours after the 365 days, so the
# full-year reconstruction has a tail of repeated hours.
function tdr_three_zones()
    case = joinpath(mktempdir(), "three_zones")
    cp(joinpath(@__DIR__, "..", "three_zones"), case)
    tdr = joinpath(case, "TDR_results")
    mkpath(tdr)
    for file in ("Demand_data.csv", "Generators_variability.csv", "Fuels_data.csv",
        "Period_map.csv")
        cp(joinpath(case, "system", file), joinpath(tdr, file))
    end
    mkpath(joinpath(case, "settings"))
    GenX.YAML.write_file(joinpath(case, "settings", "time_domain_reduction_settings.yml"),
        Dict("TimestepsPerRepPeriod" => 24, "WeightTotal" => 8770))
    return case
end

case = tdr_three_zones()
settings = GenX.default_settings()
merge!(settings,
    Dict("NetworkExpansion" => 1, "Trans_Loss_Segments" => 1, "CO2Cap" => 2,
        "StorageLosses" => 1, "MinCapReq" => 1, "ParameterScale" => 1, "UCommit" => 2,
        "OperationalReserves" => 1, "WriteShadowPrices" => 1,
        "TimeDomainReduction" => 1, "TimeDomainReductionFolder" => "TDR_results",
        "OutputFullTimeSeries" => 1))
settings["WriteOutputsSettingsDict"] = GenX.default_writeoutput()

EP, inputs = redirect_stdout(devnull) do
    with_logger(ConsoleLogger(stderr, Logging.Error)) do
        optimizer = GenX.configure_solver(case, HiGHS.Optimizer)
        inputs = GenX.load_inputs(settings, case)
        EP = GenX.generate_model(settings, inputs, optimizer)
        EP, solve_time = GenX.solve_model(EP, settings)
        inputs["solve_time"] = solve_time
        EP, inputs
    end
end

function write_results(name; kwargs...)
    setup = merge(settings, Dict{String, Any}(string(k) => v for (k, v) in kwargs))
    path = joinpath(case, name)
    redirect_stdout(devnull) do
        with_logger(ConsoleLogger(stderr, Logging.Error)) do
            GenX.write_outputs(EP, path, setup, inputs)
        end
    end
    return path
end

csv_path = write_results("results_csv")
parquet_path = write_results("results_parquet"; TimeSeriesFormat = "parquet")
duckdb_path = write_results("results_duckdb"; OutputSink = "duckdb")

# A legacy transposed CSV time series as (header row, time labels, values per series)
function read_legacy(file)
    df = CSV.read(file, DataFrame; header = false, types = String)
    t1 = findfirst(==("t1"), string.(df[!, 1]))
    values = parse.(Float64, string.(Matrix(df[t1:end, 2:end])))
    return (keys = string.(collect(df[1, 2:end])), labels = string.(df[t1:end, 1]),
        values = values, meta = df[1:(t1 - 1), :])
end

function query(sql)
    db = GenX.duckdb_open(joinpath(duckdb_path, "results.duckdb"))
    try
        return GenX.duckdb_query(db, sql)
    finally
        GenX.duckdb_close(db)
    end
end

csv_tables = [replace(f, ".csv" => "") for f in readdir(csv_path) if endswith(f, ".csv")]
db_tables = Set(query("SELECT table_name FROM information_schema.tables").table_name)

@testset "every output in every format" begin
    @test !any(endswith(".csv"), readdir(duckdb_path))   # no tables outside the database
    for name in csv_tables
        @test name in db_tables
        @test isfile(joinpath(parquet_path, name * ".csv")) ||
              isfile(joinpath(parquet_path, name * ".parquet"))
    end
    @test "time_index" in db_tables
    @test "full_year_time_index" in db_tables
    @test isfile(joinpath(parquet_path, "time_index.parquet"))
end

# Long-layout values match the CSV, series by series
function check_series(name, key)
    legacy = read_legacy(joinpath(csv_path, name * ".csv"))
    T = inputs["T"]
    @test legacy.labels == ["t$t" for t in 1:T]
    for long in (GenX.parquet_read(joinpath(parquet_path, name * ".parquet")),
        query("SELECT * FROM \"$name\""))
        sort!(long, [key, "Time_Index"])
        for (j, k) in enumerate(legacy.keys)
            k == "Total" && continue
            rows = string.(long[!, key]) .== k
            @test long.Time_Index[rows] == 1:T
            @test long.Value[rows] ≈ legacy.values[:, j]
        end
    end
end

@testset "time series values" begin
    check_series("power", "Resource")
    check_series("charge", "Resource")
    check_series("prices", "Zone")
    check_series("flow", "Line")
    check_series("emissions", "Zone")
end

@testset "annual tables" begin
    legacy = read_legacy(joinpath(csv_path, "power.csv"))
    annual_row = findfirst(==("AnnualSum"), string.(legacy.meta[!, 1]))
    expected = parse.(Float64, string.(collect(legacy.meta[annual_row, 2:end])))[1:(end - 1)]
    @test GenX.parquet_read(joinpath(parquet_path, "power_annual.parquet")).AnnualSum ≈ expected
    @test query("SELECT AnnualSum FROM power_annual").AnnualSum ≈ expected
    # flow has an annual table in the long layout even in full mode
    @test "flow_annual" in db_tables
    # the unmet reserve row is weighted like the shortfall penalty
    unmet = query("SELECT AnnualSum FROM reserves_annual WHERE Resource = 'unmet'")
    @test only(unmet.AnnualSum) ≈
          sum(value.(EP[:vUNMET_RSV]) .* inputs["omega"]) * GenX.ModelScalingFactor
end

@testset "full-year reconstruction" begin
    legacy = read_legacy(joinpath(csv_path, "Full_TimeSeries", "power.csv"))
    @test legacy.labels == ["t$t" for t in 1:8770]
    pq = GenX.parquet_read(joinpath(parquet_path, "Full_TimeSeries", "power.parquet"))
    view = sort!(query("SELECT * FROM power_full"), [:Resource, :Time_Index])
    for long in (sort!(pq, [:Resource, :Time_Index]), view)
        for (j, k) in enumerate(legacy.keys)
            k == "Total" && continue
            rows = long.Resource .== k
            @test long.Time_Index[rows] == 1:8770
            @test long.Value[rows] ≈ legacy.values[:, j]
        end
    end
end

end # module TestOutputFormats
