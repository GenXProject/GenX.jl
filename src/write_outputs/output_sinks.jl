@doc raw"""
    OutputSink

Where `write_outputs` sends results. Chosen from the `OutputSink` and
`TimeSeriesFormat` settings by [`output_sink`](@ref):

- [`FileSink`](@ref) (`OutputSink: files`, the default): one file per output in
  the results folder. Tables are always CSV; time series use `TimeSeriesFormat`.
- [`DuckDBSink`](@ref) (`OutputSink: duckdb`): every table in one DuckDB
  database, `results.duckdb`, in the results folder.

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
(long layout).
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
the long layout.

Tables are written to a temporary file next to `file`, which replaces `file`
only once every writer has succeeded (see [`with_output_sink`](@ref)). If
writing fails, an existing `file` is left as it was.
"""
mutable struct DuckDBSink <: OutputSink
    file::String                # final database file
    tmpfile::String             # file being written
    db::Any                     # DuckDB.DB, opened by the DuckDB extension
    has_period_map::Bool
end

function DuckDBSink(file::AbstractString)
    tmpfile = string(file, ".tmp-", getpid(), "-", rand(UInt32))
    rm(tmpfile; force = true)
    return DuckDBSink(String(file), tmpfile, duckdb_open(tmpfile), false)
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
        return FileSink(string(get(setup, "TimeSeriesFormat", "csv")))
    elseif kind == "duckdb"
        return DuckDBSink(joinpath(path, DUCKDB_FILENAME))
    end
    throw(ArgumentError("OutputSink must be one of $(join(OUTPUT_SINKS, ", ")); got $kind"))
end

const OUTPUT_SINK_KEY = :GenX_output_sink

"""
    with_output_sink(f, sink)

Call `f()` with `sink` as the active output sink, then close the sink. A
[`DuckDBSink`](@ref) replaces its database file only if `f()` succeeds.
"""
function with_output_sink(f, sink::OutputSink)
    succeeded = false
    try
        result = task_local_storage(f, OUTPUT_SINK_KEY, sink)
        succeeded = true
        return result
    finally
        close_sink(sink; succeeded)
    end
end

active_output_sink() = get(task_local_storage(), OUTPUT_SINK_KEY, nothing)
current_output_sink() = something(active_output_sink(), FileSink())

close_sink(::OutputSink; succeeded::Bool = true) = nothing
function close_sink(sink::DuckDBSink; succeeded::Bool = true)
    if !isnothing(sink.db)
        duckdb_close(sink.db)
        sink.db = nothing
        if succeeded
            mv(sink.tmpfile, sink.file; force = true)
        else
            rm(sink.tmpfile; force = true)
        end
    end
end

uses_long_layout(sink::FileSink) = sink.timeseries_format == "parquet"
uses_long_layout(::DuckDBSink) = true

"""
    long_layout_active()

Whether the active sink writes time series in the long layout (Parquet or
DuckDB), so that writers can drop quirks that only the legacy CSV layout keeps.
"""
long_layout_active() = uses_long_layout(current_output_sink())

"""
    check_output_settings(settings)

Warn about output settings that have no effect.
"""
function check_output_settings(settings::AbstractDict)
    if settings["OutputSink"] == "duckdb" && settings["TimeSeriesFormat"] != "csv"
        @warn "TimeSeriesFormat: $(settings["TimeSeriesFormat"]) is ignored with OutputSink: duckdb; every output is written to $DUCKDB_FILENAME."
    end
    return nothing
end

################################################################################
# DuckDB backend, used for DuckDB and Parquet output
################################################################################

duckdb_open(file::AbstractString) = DuckDB.DB(file)

duckdb_close(db::DuckDB.DB) = close(db)

duckdb_execute(db::DuckDB.DB, sql::AbstractString) = (DuckDB.execute(db, sql); nothing)

duckdb_query(db::DuckDB.DB, sql::AbstractString) = DataFrame(DuckDB.execute(db, sql))

# Run `sql` with `df` registered as the view `_genx_df`
function with_registered(f, db::DuckDB.DB, df::DataFrame)
    viewname = "_genx_df"
    DuckDB.register_data_frame(db, df, viewname)
    try
        return f(viewname)
    finally
        DuckDB.unregister_data_frame(db, viewname)
    end
end

function duckdb_write(db::DuckDB.DB, name::AbstractString, df::DataFrame)
    with_registered(db, df) do viewname
        DuckDB.execute(db,
            "CREATE OR REPLACE TABLE $(sql_name(name)) AS SELECT * FROM $viewname")
    end
    return nothing
end

sql_string(s::AbstractString) = "'" * replace(s, "'" => "''") * "'"

# Parquet files are read and written through a temporary in-memory database
function with_memory_db(f)
    db = DuckDB.DB()
    try
        return f(db)
    finally
        close(db)
    end
end

function parquet_write(file::AbstractString, df::DataFrame)
    with_memory_db() do db
        with_registered(db, df) do viewname
            DuckDB.execute(db,
                "COPY (SELECT * FROM $viewname) TO $(sql_string(file)) (FORMAT PARQUET, COMPRESSION ZSTD)")
        end
    end
    return nothing
end

parquet_read(file::AbstractString) = with_memory_db() do db
    DataFrame(DuckDB.execute(db, "SELECT * FROM read_parquet($(sql_string(file)))"))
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

Read back the output table `name` written to the results folder `path`.

While an output sink is active (as when GenX builds the multi-stage summaries),
the table is read the way that sink writes it: from `results.duckdb` for
DuckDB, or from `name.csv` (or the time-series file in the sink's format) for
files. Files left in `path` by a run with another sink are ignored. With no
active sink, `results.duckdb` is read if present, otherwise `name.csv`,
`name.csv.gz` or `name.parquet`.
"""
read_table(path::AbstractString, name::AbstractString) =
    read_table(active_output_sink(), path, name)

read_table(::DuckDBSink, path, name) = read_duckdb_table(path, name)

function read_table(sink::FileSink, path, name)
    file = table_file(sink, path, name)
    isnothing(file) && throw(ArgumentError("No output table \"$name\" in $path"))
    return read_table_file(file)
end

function read_table(::Nothing, path, name)
    isfile(joinpath(path, DUCKDB_FILENAME)) && return read_duckdb_table(path, name)
    for ext in (".csv", ".csv.gz", ".parquet")
        file = joinpath(path, name * ext)
        isfile(file) && return read_table_file(file)
    end
    throw(ArgumentError("No output table \"$name\" in $path"))
end

function read_duckdb_table(path, name)
    dbfile = joinpath(path, DUCKDB_FILENAME)
    isfile(dbfile) || throw(ArgumentError("No $DUCKDB_FILENAME in $path"))
    return with_duckdb_file(db -> duckdb_query(db, "SELECT * FROM " * sql_name(name)),
        dbfile)
end

# Tables are CSV; time series use the sink's format
function table_file(sink::FileSink, path, name)
    exts = unique([".csv", "." * sink.timeseries_format])
    for ext in exts
        file = joinpath(path, name * ext)
        isfile(file) && return file
    end
    return nothing
end

function read_table_file(file::AbstractString)
    endswith(file, ".parquet") && return parquet_read(file)
    return CSV.read(file, DataFrame, header = 1)
end

function with_duckdb_file(f, dbfile::AbstractString)
    db = duckdb_open(dbfile)
    try
        return f(db)
    finally
        duckdb_close(db)
    end
end

"""
    has_table(path, name) -> Bool

Whether the results folder `path` holds the output table `name`. Like
[`read_table`](@ref), looks only where the active sink writes, if any.
"""
has_table(path::AbstractString, name::AbstractString) =
    has_table(active_output_sink(), path, name)

has_table(::DuckDBSink, path, name) = has_duckdb_table(path, name)

function has_duckdb_table(path, name)
    dbfile = joinpath(path, DUCKDB_FILENAME)
    isfile(dbfile) || return false
    found = with_duckdb_file(dbfile) do db
        duckdb_query(db,
            "SELECT count(*) AS n FROM information_schema.tables WHERE table_name = " *
            "'" * replace(name, "'" => "''") * "'")
    end
    return only(found.n) > 0
end

has_table(sink::FileSink, path, name) = !isnothing(table_file(sink, path, name))

function has_table(::Nothing, path, name)
    isfile(joinpath(path, DUCKDB_FILENAME)) &&
        return has_duckdb_table(path, name)
    return any(isfile(joinpath(path, name * ext)) for ext in (".csv", ".csv.gz", ".parquet"))
end

sql_name(name::AbstractString) = "\"" * replace(name, "\"" => "\"\"") * "\""

################################################################################
# Long ("tidy") layout for time series
################################################################################

const TIME_COLUMNS = Dict("t" => "Time_Index", "w" => "Rep_Period_Index",
    "n" => "Period_Index")

time_column(ts) = ts.time_column

# Columns that identify a series; the rest of `index` are per-series attributes
key_names(ts) = names(ts.index)[1:(ts.nkeys)]

has_per_series_table(ts) = !isnothing(ts.annual) || ncol(ts.index) > ts.nkeys

@doc raw"""
    timeseries_long_dataframe(ts; values = ts.values, time_column = time_column(ts))

One row per series and time step: the key columns of `index`, the time column
and `Value`. Rows are ordered by series, then time.
"""
function timeseries_long_dataframe(ts; values::AbstractMatrix = ts.values,
        time_column::AbstractString = time_column(ts))
    n, T = size(values)
    df = ts.index[repeat(1:n, inner = T), key_names(ts)]
    df[!, time_column] = repeat(1:T, outer = n)
    df.Value = vec(permutedims(values))
    return df
end

"""
    timeseries_annual_dataframe(ts)

One row per series: all the `index` columns and `AnnualSum`, if any.
"""
function timeseries_annual_dataframe(ts)
    df = copy(ts.index)
    if !isnothing(ts.annual)
        df.AnnualSum = collect(Float64, ts.annual)
    end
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
