module TestTimeSeriesOutput

using Test
using DataFrames
using GenX

function write_and_read(ts, setup)
    dir = mktempdir()
    GenX.write_timeseries(dir, setup, ts)
    return readlines(joinpath(dir, ts.name * ".csv"))
end

setup(mode) = Dict("WriteOutputs" => mode,
    "OutputFullTimeSeries" => 0,
    "TimeDomainReduction" => 0)

index = DataFrame(Resource = ["a", "b"], Zone = [1, 2])
values = [1.0 2.0 3.0; 4.0 5.0 6.0]
inputs = Dict("omega" => [1.0, 1.0, 2.0])

@testset "TimeSeriesOutput" begin
    ts = GenX.TimeSeriesOutput("power", index, values;
        annual = GenX.annual_sum(values, inputs), total = true)

    @test write_and_read(ts, setup("full")) == ["Resource,a,b,Total",
        "Zone,1,2,0",
        "AnnualSum,9.0,21.0,30.0",
        "t1,1.0,4.0,5.0",
        "t2,2.0,5.0,7.0",
        "t3,3.0,6.0,9.0"]

    @test write_and_read(ts, setup("annual")) == ["Resource,Zone,AnnualSum",
        "a,1,9.0",
        "b,2,21.0",
        "Total,0,30.0"]

    # no annual form: always written in full
    prices = GenX.TimeSeriesOutput("prices", DataFrame(Zone = [1, 2]), values;
        time_prefix = "n")
    @test write_and_read(prices, setup("annual")) == ["Zone,1,2",
        "n1,1.0,4.0",
        "n2,2.0,5.0",
        "n3,3.0,6.0"]

    # total over a subset of rows
    partial = GenX.TimeSeriesOutput("reserves", index, values;
        annual = [9.0, 21.0], total = [1])
    @test write_and_read(partial, setup("full"))[end] == "t3,3.0,6.0,3.0"

    @test_throws DimensionMismatch GenX.TimeSeriesOutput("bad", index, values[1:1, :])
    @test_throws DimensionMismatch GenX.TimeSeriesOutput("bad", index, values;
        annual = [1.0])
end

@testset "csv.gz time series" begin
    ts = GenX.TimeSeriesOutput("power", index, values;
        annual = GenX.annual_sum(values, inputs), total = true)
    dir = mktempdir()
    GenX.with_output_sink(GenX.FileSink("csv.gz")) do
        GenX.write_timeseries(dir, setup("full"), ts)
    end
    @test !isfile(joinpath(dir, "power.csv"))
    gz = GenX.CSV.read(joinpath(dir, "power.csv.gz"), DataFrame; header = false)
    plain = GenX.CSV.read(IOBuffer(join(write_and_read(ts, setup("full")), "\n")),
        DataFrame; header = false)
    @test isequal(gz, plain)
end

@testset "long layout" begin
    ts = GenX.TimeSeriesOutput("power", index, values;
        annual = GenX.annual_sum(values, inputs), total = true)
    long = GenX.timeseries_long_dataframe(ts)
    @test names(long) == ["Resource", "Zone", "Time_Index", "Value"]
    @test long.Resource == ["a", "a", "a", "b", "b", "b"]
    @test long.Time_Index == [1, 2, 3, 1, 2, 3]
    @test long.Value == [1.0, 2.0, 3.0, 4.0, 5.0, 6.0]
    annual = GenX.timeseries_annual_dataframe(ts)
    @test annual.AnnualSum == [9.0, 21.0]

    init = GenX.TimeSeriesOutput("StorageInit", index, values; time_prefix = "n")
    @test "Period_Index" in names(GenX.timeseries_long_dataframe(init))
    evol = GenX.TimeSeriesOutput("StorageEvol", index, values; time_prefix = "n",
        time_column = "Full_Time_Index")
    @test names(GenX.timeseries_long_dataframe(evol)) ==
          ["Resource", "Zone", "Full_Time_Index", "Value"]

    # per-series attributes go to the annual table, not every hourly row
    attrs = GenX.TimeSeriesOutput("emissions",
        DataFrame(Zone = [1, 2], CO2_Price = [10.0, 20.0]), values; nkeys = 1,
        annual = [9.0, 21.0])
    @test names(GenX.timeseries_long_dataframe(attrs)) == ["Zone", "Time_Index", "Value"]
    @test names(GenX.timeseries_annual_dataframe(attrs)) == ["Zone", "CO2_Price", "AnnualSum"]
end

@testset "write_table and read_table" begin
    dir = mktempdir()
    df = DataFrame(Resource = ["a", "b"], Capacity = [1.5, 2.5])
    GenX.write_table(dir, "capacity", df)
    @test readlines(joinpath(dir, "capacity.csv")) == ["Resource,Capacity", "a,1.5", "b,2.5"]
    @test GenX.read_table(dir, "capacity") == df
    @test_throws ArgumentError GenX.read_table(dir, "missing_table")
end

@testset "typed_columns" begin
    df = DataFrame(a = Any[1, 2], b = Any["x", 1.5], c = Union{Missing, Any}[missing, 2.0],
        d = [GenX.MOI.OPTIMAL, GenX.MOI.TIME_LIMIT])
    typed = GenX.typed_columns(df)
    @test typed.d == ["OPTIMAL", "TIME_LIMIT"]
    @test eltype(typed.a) == Int
    @test eltype(typed.b) == String
    @test eltype(typed.c) == Union{Missing, Float64}
end

@testset "full-year time steps" begin
    period_map = DataFrame(Period_Index = 1:3, Rep_Period = [1, 5, 1],
        Rep_Period_Index = [1, 2, 1])
    # 3 periods of 2 hours plus 1 leftover hour
    @test GenX.full_year_time_steps(period_map, 2, 7) == [1, 2, 3, 4, 1, 2, 2]
    @test_throws ArgumentError GenX.full_year_time_steps(period_map, 2, 1)
end

# A case folder with a TDR period map: 3 periods of 2 hours over 2 representative
# periods, and WeightTotal = 7, so 1 leftover hour repeats the last one.
function tdr_case()
    case = mktempdir()
    mkpath(joinpath(case, "settings"))
    mkpath(joinpath(case, "TDR_results"))
    GenX.CSV.write(joinpath(case, "TDR_results", "Period_map.csv"),
        DataFrame(Period_Index = 1:3, Rep_Period = [1, 5, 1], Rep_Period_Index = [1, 2, 1]))
    GenX.YAML.write_file(joinpath(case, "settings", "time_domain_reduction_settings.yml"),
        Dict("TimestepsPerRepPeriod" => 2, "WeightTotal" => 7))
    results = joinpath(case, "results")
    mkpath(joinpath(results, "Full_TimeSeries"))
    return results
end

tdr_setup(mode = "full") = Dict("WriteOutputs" => mode, "OutputFullTimeSeries" => 1,
    "TimeDomainReduction" => 1, "MultiStage" => 0,
    "TimeDomainReductionFolder" => "TDR_results",
    "OutputFullTimeSeriesFolder" => "Full_TimeSeries")

@testset "full-year reconstruction, every format" begin
    steps = [1, 2, 3, 4, 1, 2, 2]
    vals = [1.0 2.0 3.0 4.0; 5.0 6.0 7.0 8.0]
    power = GenX.TimeSeriesOutput("power", index, vals; annual = [10.0, 26.0],
        total = true, reconstruct = true)
    prices = GenX.TimeSeriesOutput("prices", DataFrame(Zone = [1, 2]), vals;
        reconstruct = true)
    for ts in (power, prices)
        expected = vals[:, steps]
        # CSV: header rows, then t1..t7 once each
        path = tdr_case()
        GenX.write_timeseries(path, tdr_setup(), ts)
        csv = GenX.CSV.read(joinpath(path, "Full_TimeSeries", ts.name * ".csv"),
            DataFrame; header = false)
        t1 = findfirst(==("t1"), csv[!, 1])
        @test csv[t1:end, 1] == ["t$t" for t in 1:7]
        @test parse.(Float64, string.(Matrix(csv[t1:end, 2:3]))) == permutedims(expected)
        # Parquet and DuckDB give the same hours and values
        path = tdr_case()
        GenX.with_output_sink(GenX.FileSink("parquet")) do
            GenX.write_timeseries(path, tdr_setup(), ts)
        end
        pq = GenX.parquet_read(joinpath(path, "Full_TimeSeries", ts.name * ".parquet"))
        @test pq.Time_Index == repeat(1:7, outer = 2)
        @test pq.Value == vec(permutedims(expected))
        path = tdr_case()
        settings = merge(tdr_setup(), Dict("OutputSink" => "duckdb"))
        GenX.with_output_sink(GenX.output_sink(path, settings)) do
            GenX.write_timeseries(path, settings, ts)
        end
        db = GenX.duckdb_open(joinpath(path, "results.duckdb"))
        full = GenX.duckdb_query(db,
            "SELECT * FROM $(ts.name)_full ORDER BY $(names(ts.index)[1]), Time_Index")
        GenX.duckdb_close(db)
        @test full.Time_Index == repeat(1:7, outer = 2)
        @test full.Value == vec(permutedims(expected))
    end
end

@testset "parquet and duckdb" begin
    ts = GenX.TimeSeriesOutput("power", index, values;
        annual = GenX.annual_sum(values, inputs), total = true)
    long = GenX.timeseries_long_dataframe(ts)

    dir = mktempdir()
    GenX.with_output_sink(GenX.FileSink("parquet")) do
        GenX.write_timeseries(dir, setup("full"), ts)
        GenX.write_table(dir, "capacity", DataFrame(Resource = ["a"], Capacity = [1.0]))
    end
    @test GenX.read_table(dir, "power") == long
    @test GenX.read_table(dir, "power_annual").AnnualSum == [9.0, 21.0]
    @test isfile(joinpath(dir, "capacity.csv"))   # tables stay CSV
    @test sort(readdir(dir)) == ["capacity.csv", "power.parquet", "power_annual.parquet"]

    dir = mktempdir()
    settings = merge(setup("annual"), Dict("OutputSink" => "duckdb"))
    GenX.with_output_sink(GenX.output_sink(dir, settings)) do
        GenX.write_timeseries(dir, settings, ts)
        GenX.write_table(dir, "capacity", DataFrame(Resource = ["a"], Capacity = [1.0]))
        GenX.write_table(dir, "headerless",
            DataFrame(x1 = Any["p", 1.0, 2.0], x2 = Any["q", 3.0, 4.0]); header = false)
    end
    @test readdir(dir) == ["results.duckdb"]
    @test GenX.read_table(dir, "capacity").Capacity == [1.0]
    @test GenX.read_table(dir, "power_annual").AnnualSum == [9.0, 21.0]
    @test names(GenX.read_table(dir, "headerless")) == ["p", "q"]
    # annual mode: no hourly table
    @test_throws Exception GenX.read_table(dir, "power")
end

@testset "policy slack in annual mode" begin
    # AnnualSum and Penalty are per-constraint columns of the slack outputs
    slack = GenX.TimeSeriesOutput("ReserveMargin_slack_and_penalties",
        DataFrame(CRM_Constraint = [:CapRes_1], AnnualSum = [4.0], Penalty = [400.0]),
        [1.0 0.0 1.5]; nkeys = 1, annual_layout = true)
    @test write_and_read(slack, setup("annual")) ==
          ["CRM_Constraint,AnnualSum,Penalty", "CapRes_1,4.0,400.0"]
    for mode in ("annual", "full")
        dir = mktempdir()
        settings = merge(setup(mode), Dict("OutputSink" => "duckdb"))
        GenX.with_output_sink(GenX.output_sink(dir, settings)) do
            GenX.write_timeseries(dir, settings, slack)
        end
        per_constraint = GenX.read_table(dir, "ReserveMargin_slack_and_penalties_annual")
        @test names(per_constraint) == ["CRM_Constraint", "AnnualSum", "Penalty"]
        @test per_constraint.Penalty == [400.0]
    end
end

@testset "read_table follows the active sink" begin
    # stale results from a run with the other sink must be ignored
    dir = mktempdir()
    GenX.write_table(dir, "capacity", DataFrame(EndCap = [2.0]))       # capacity.csv
    db_settings = Dict("OutputSink" => "duckdb")
    GenX.with_output_sink(GenX.output_sink(dir, db_settings)) do
        GenX.write_table(dir, "capacity", DataFrame(EndCap = [1.0]))   # results.duckdb
    end
    GenX.with_output_sink(GenX.FileSink()) do
        @test GenX.read_table(dir, "capacity").EndCap == [2.0]
        @test !GenX.has_table(dir, "costs")
    end
    other = mktempdir()
    GenX.with_output_sink(GenX.output_sink(other, db_settings)) do
        @test GenX.read_table(dir, "capacity").EndCap == [1.0]
        @test GenX.has_table(dir, "capacity")
    end

    # multi-stage summary built from CSV stage results despite stale databases
    outpath = mktempdir()
    for p in 1:2
        stage = joinpath(outpath, "results_p$p")
        mkpath(stage)
        GenX.with_output_sink(GenX.output_sink(stage, db_settings)) do
            GenX.write_table(stage, "capacity",
                DataFrame(Resource = ["a"], Zone = [1], StartCap = [0.0], EndCap = [-1.0]))
        end
        GenX.write_table(stage, "capacity",
            DataFrame(Resource = ["a"], Zone = [1], StartCap = [0.0], EndCap = [Float64(p)]))
    end
    GenX.with_output_sink(GenX.output_sink(outpath, Dict("OutputSink" => "files"))) do
        GenX.write_multi_stage_capacities_discharge(outpath, Dict("NumStages" => 2))
    end
    summary = GenX.CSV.read(joinpath(outpath, "capacities_multi_stage.csv"), DataFrame)
    @test summary.EndCap_p1 == [1.0]
    @test summary.EndCap_p2 == [2.0]
end

@testset "duckdb file replaced only on success" begin
    dir = mktempdir()
    settings = Dict("OutputSink" => "duckdb")
    GenX.with_output_sink(GenX.output_sink(dir, settings)) do
        GenX.write_table(dir, "capacity", DataFrame(EndCap = [1.0]))
    end
    @test_throws ErrorException GenX.with_output_sink(GenX.output_sink(dir, settings)) do
        GenX.write_table(dir, "capacity", DataFrame(EndCap = [2.0]))
        error("writer failed")
    end
    @test readdir(dir) == ["results.duckdb"]                # no temporary file left
    @test GenX.read_table(dir, "capacity").EndCap == [1.0]  # previous results kept
end

@testset "output settings" begin
    settings = Dict{Any, Any}(GenX.default_settings())
    settings["OutputSink"] = "duckdb"
    settings["TimeSeriesFormat"] = "csv.gz"
    @test_logs (:warn, r"ignored") GenX.check_output_settings(settings)
    settings["TimeSeriesFormat"] = "csv"
    @test_logs GenX.check_output_settings(settings)
end

end # module TestTimeSeriesOutput
