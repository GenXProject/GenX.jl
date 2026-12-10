module TestTimeSeriesOutput

using Test
using DataFrames
using GenX
using DuckDB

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

    lds = GenX.TimeSeriesOutput("StorageEvol", index, values; time_prefix = "n")
    @test "Period_Index" in names(GenX.timeseries_long_dataframe(lds))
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
end

# Parquet and DuckDB output come from the DuckDB package extension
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

end # module TestTimeSeriesOutput
