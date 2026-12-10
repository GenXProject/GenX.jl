@doc raw"""
    OutputSink

Where `write_outputs` sends results. Chosen from the `OutputSink` and
`TimeSeriesFormat` settings by [`output_sink`](@ref):

- [`FileSink`](@ref) (`OutputSink: files`, the default): one file per output in
  the results folder. Tables are always CSV; time series use `TimeSeriesFormat`.
- [`DuckDBSink`](@ref) (`OutputSink: duckdb`): every table in one DuckDB
  database, `results.duckdb`, in the results folder. Requires `using DuckDB`.

Writers do not take a sink argument: [`write_table`](@ref) and
[`write_timeseries`](@ref) use the sink made active by
[`with_output_sink`](@ref), and fall back to plain CSV files when none is active.
"""
abstract type OutputSink end

const TIMESERIES_FORMATS = ("csv", "csv.gz", "parquet")
const OUTPUT_SINKS = ("files", "duckdb")

"""
    FileSink(timeseries_format = "csv")

Write each output to its own file. `timeseries_format` is one of `"csv"`
(GenX's transposed layout), `"csv.gz"` (the same, gzipped) or `"parquet"`
(long layout, requires `using DuckDB`).
"""
struct FileSink <: OutputSink
    timeseries_format::String
    function FileSink(timeseries_format::AbstractString = "csv")
        fmt = lowercase(timeseries_format)
        fmt in TIMESERIES_FORMATS ||
            throw(ArgumentError("TimeSeriesFormat must be one of $(join(TIMESERIES_FORMATS, ", ")); got $timeseries_format"))
        return new(fmt)
    end
end

"""
    DuckDBSink(file)

Write every output as a table in the DuckDB database `file`. Time series use
the long layout. Requires `using DuckDB`.
"""
mutable struct DuckDBSink <: OutputSink
    file::String
    db::Any                     # DuckDB.DB, opened by the DuckDB extension
    has_period_map::Bool
end

const DUCKDB_FILENAME = "results.duckdb"

"""
    output_sink(path, setup) -> OutputSink

The sink selected by `setup["OutputSink"]` and `setup["TimeSeriesFormat"]` for
the results folder `path`.
"""
function output_sink(path::AbstractString, setup::Dict)
    kind = lowercase(string(get(setup, "OutputSink", "files")))
    if kind == "files"
        format = string(get(setup, "TimeSeriesFormat", "csv"))
        format == "parquet" && require_duckdb("Parquet output")
        return FileSink(format)
    elseif kind == "duckdb"
        require_duckdb("DuckDB output")
        file = joinpath(path, DUCKDB_FILENAME)
        rm(file; force = true)
        return DuckDBSink(file, duckdb_open(file), false)
    end
    throw(ArgumentError("OutputSink must be one of $(join(OUTPUT_SINKS, ", ")); got $kind"))
end

const OUTPUT_SINK_KEY = :GenX_output_sink

"""
    with_output_sink(f, sink)

Call `f()` with `sink` as the active output sink, then close the sink.
"""
function with_output_sink(f, sink::OutputSink)
    try
        return task_local_storage(f, OUTPUT_SINK_KEY, sink)
    finally
        close_sink(sink)
    end
end

current_output_sink() = get(task_local_storage(), OUTPUT_SINK_KEY, FileSink())

close_sink(::OutputSink) = nothing
function close_sink(sink::DuckDBSink)
    if !isnothing(sink.db)
        duckdb_close(sink.db)
        sink.db = nothing
    end
end

uses_long_layout(sink::FileSink) = sink.timeseries_format == "parquet"
uses_long_layout(::DuckDBSink) = true

################################################################################
# Optional backend: DuckDB (package extension), used for DuckDB and Parquet
################################################################################

# Implemented in ext/GenXDuckDBExt.jl
function duckdb_open end
function duckdb_close end
function duckdb_write end      # (db, name, df)
function duckdb_execute end    # (db, sql)
function duckdb_query end      # (db, sql) -> DataFrame
function parquet_write end     # (file, df)
function parquet_read end      # (file) -> DataFrame

function require_duckdb(feature::AbstractString)
    if isnothing(Base.get_extension(@__MODULE__, :GenXDuckDBExt))
        error("""$feature requires the DuckDB package.
              Install it with `import Pkg; Pkg.add("DuckDB")` and run `using DuckDB` before running GenX.""")
    end
    return nothing
end

"""
    typed_columns(df) -> DataFrame

A copy of `df` whose columns have concrete element types, as required by
Parquet and DuckDB: inline strings become `String`, `Any` columns are narrowed,
and anything other than numbers and text (mixed columns, enums) becomes text.
"""
function typed_columns(df::DataFrame)
    out = DataFrame()
    for name in names(df)
        col = df[!, name]
        T = nonmissingtype(eltype(col))
        if T <: AbstractString && T !== String
            col = [ismissing(x) ? missing : String(x) for x in col]
        elseif !isconcretetype(T)
            col = identity.(col)
        end
        # store anything other than numbers and text (e.g. solver status enums) as text
        T = nonmissingtype(eltype(col))
        if !(isconcretetype(T) && (T <: Real || T === String))
            col = [ismissing(x) ? missing : string(x) for x in col]
        end
        out[!, name] = col
    end
    return out
end

################################################################################
# Tables
################################################################################

@doc raw"""
    write_table(path, name, df; header = true)

Write the output table `name` (e.g. `"capacity"`) to the active sink: `name.csv`
in `path` for files, or table `name` in the database. `header = false` writes a
CSV without a header row; in a database the first row becomes the column names.
"""
write_table(path::AbstractString, name::AbstractString, df::DataFrame; header::Bool = true) =
    write_table(current_output_sink(), path, name, df; header)

function write_table(::FileSink, path, name, df; header = true)
    CSV.write(joinpath(path, name * ".csv"), df; header)
    return nothing
end

function write_table(sink::DuckDBSink, path, name, df; header = true)
    if !header
        colnames = Symbol.(string.(collect(df[1, :])))
        df = DataFrame(df[2:end, :], colnames; makeunique = true)
    end
    duckdb_write(sink.db, name, typed_columns(df))
    return nothing
end

"""
    read_table(path, name) -> DataFrame

Read back the output table `name` written to the results folder `path`, from
`results.duckdb` if present, otherwise from `name.csv`, `name.csv.gz` or
`name.parquet`.
"""
function read_table(path::AbstractString, name::AbstractString)
    dbfile = joinpath(path, DUCKDB_FILENAME)
    if isfile(dbfile)
        require_duckdb("Reading DuckDB output")
        db = duckdb_open(dbfile)
        try
            return duckdb_query(db, "SELECT * FROM " * sql_name(name))
        finally
            duckdb_close(db)
        end
    end
    for ext in (".csv", ".csv.gz")
        file = joinpath(path, name * ext)
        isfile(file) && return CSV.read(file, DataFrame, header = 1)
    end
    file = joinpath(path, name * ".parquet")
    if isfile(file)
        require_duckdb("Reading Parquet output")
        return parquet_read(file)
    end
    throw(ArgumentError("No output table \"$name\" in $path"))
end

"""
    has_table(path, name) -> Bool

Whether the results folder `path` holds the output table `name`, in
`results.duckdb` or as `name.csv`, `name.csv.gz` or `name.parquet`.
"""
function has_table(path::AbstractString, name::AbstractString)
    dbfile = joinpath(path, DUCKDB_FILENAME)
    if isfile(dbfile)
        require_duckdb("Reading DuckDB output")
        db = duckdb_open(dbfile)
        try
            found = duckdb_query(db,
                "SELECT count(*) AS n FROM information_schema.tables WHERE table_name = " *
                "'" * replace(name, "'" => "''") * "'")
            return only(found.n) > 0
        finally
            duckdb_close(db)
        end
    end
    return any(isfile(joinpath(path, name * ext)) for ext in (".csv", ".csv.gz", ".parquet"))
end

sql_name(name::AbstractString) = "\"" * replace(name, "\"" => "\"\"") * "\""

################################################################################
# Long ("tidy") layout for time series
################################################################################

const TIME_COLUMNS = Dict("t" => "Time_Index", "w" => "Rep_Period_Index",
    "n" => "Period_Index")

time_column(ts) = TIME_COLUMNS[ts.time_prefix]

@doc raw"""
    timeseries_long_dataframe(ts; values = ts.values, time_column = time_column(ts))

One row per series and time step: the `index` columns, the time column and
`Value`. Rows are ordered by series, then time.
"""
function timeseries_long_dataframe(ts; values::AbstractMatrix = ts.values,
        time_column::AbstractString = time_column(ts))
    n, T = size(values)
    df = ts.index[repeat(1:n, inner = T), :]
    df[!, time_column] = repeat(1:T, outer = n)
    df.Value = vec(permutedims(values))
    return df
end

"""
    timeseries_annual_dataframe(ts)

One row per series: the `index` columns and `AnnualSum`.
"""
function timeseries_annual_dataframe(ts)
    df = copy(ts.index)
    df.AnnualSum = collect(Float64, ts.annual)
    return df
end

"""
    write_time_index(path, inputs)

Write `time_index`, the companion table for long-layout time series: each time
step's representative period and weight.
"""
function write_time_index(path::AbstractString, inputs::Dict)
    sink = current_output_sink()
    uses_long_layout(sink) || return nothing
    T = inputs["T"]
    hours = inputs["hours_per_subperiod"]
    df = DataFrame(Time_Index = 1:T,
        Rep_Period_Index = div.(0:(T - 1), hours) .+ 1,
        Weight = inputs["omega"])
    write_long_table(sink, path, "time_index", df)
end

write_long_table(::FileSink, path, name, df) =
    parquet_write(joinpath(path, name * ".parquet"), typed_columns(df))
write_long_table(sink::DuckDBSink, path, name, df) =
    duckdb_write(sink.db, name, typed_columns(df))
