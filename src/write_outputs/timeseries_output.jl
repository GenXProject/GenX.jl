@doc raw"""
    TimeSeriesOutput

A time-indexed model output: one row ("series") per resource, zone, line, etc.,
and one column per time step.

Every time-series output file is described by one of these and written by
[`write_timeseries`](@ref), which owns the on-disk layout. Writers only gather
the data.

# Fields
- `name`: base file name without extension, e.g. `"power"`.
- `index`: one row per series. The first `nkeys` columns identify the series
  (e.g. `Resource, Zone`); any remaining columns are per-series attributes
  (e.g. `CO2_Price_1`). Columns are written in this order.
- `nkeys`: number of identifying columns at the start of `index`.
- `values`: `n_series × n_time` matrix, already in output units.
- `annual`: the `AnnualSum` column (written after `index`), or `nothing`.
- `total`: whether to append a `Total` row: `true` sums all series, a vector of
  row numbers sums only those rows, `false` writes no total.
- `time_prefix`: label prefix for time steps in the CSV layout: `"t"` (hours),
  `"n"` (modeled periods) or `"w"` (representative periods).
- `time_column`: name of the time column in the long layout. Defaults to
  `Time_Index`, `Period_Index` or `Rep_Period_Index` according to
  `time_prefix`.
- `annual_layout`: whether this output has an annual-only form. When
  `WriteOutputs` is `"annual"`, such outputs are written without time columns.
- `reconstruct`: whether to also write the full-year reconstruction when
  `OutputFullTimeSeries` and `TimeDomainReduction` are both on.
"""
struct TimeSeriesOutput
    name::String
    index::DataFrame
    nkeys::Int
    values::Matrix{Float64}
    annual::Union{Nothing, AbstractVector}
    total::Union{Bool, Vector{Int}}
    time_prefix::String
    time_column::String
    annual_layout::Bool
    reconstruct::Bool
end

function TimeSeriesOutput(name::AbstractString,
        index::DataFrame,
        values::AbstractMatrix;
        nkeys::Integer = ncol(index),
        annual::Union{Nothing, AbstractVector} = nothing,
        total::Union{Bool, AbstractVector{<:Integer}} = false,
        time_prefix::AbstractString = "t",
        time_column::AbstractString = TIME_COLUMNS[time_prefix],
        annual_layout::Bool = !isnothing(annual),
        reconstruct::Bool = false)
    nrow(index) == size(values, 1) ||
        throw(DimensionMismatch("$name: index has $(nrow(index)) rows but values has $(size(values, 1))"))
    isnothing(annual) || length(annual) == nrow(index) ||
        throw(DimensionMismatch("$name: annual has $(length(annual)) entries but index has $(nrow(index)) rows"))
    1 <= nkeys <= ncol(index) ||
        throw(ArgumentError("$name: nkeys must be between 1 and $(ncol(index))"))
    values = values isa Matrix{Float64} ? values : Matrix{Float64}(values)
    total = total isa Bool ? total : collect(Int, total)
    return TimeSeriesOutput(String(name), index, nkeys, values, annual, total,
        String(time_prefix), String(time_column), annual_layout, reconstruct)
end

"""
    annual_sum(values::AbstractMatrix, inputs::Dict)

Weighted annual sum of each series (`values * omega`).
"""
annual_sum(values::AbstractMatrix, inputs::Dict) = values * inputs["omega"]

"""
    resource_timeseries(name, inputs, ids, values; kwargs...)

A [`TimeSeriesOutput`](@ref) indexed by `Resource` and `Zone` for the resources
`ids`, with an `AnnualSum` column and a `Total` row.
"""
function resource_timeseries(name::AbstractString, inputs::Dict,
        ids::AbstractVector{<:Integer}, values::AbstractMatrix; kwargs...)
    index = DataFrame(Resource = inputs["RESOURCE_NAMES"][ids],
        Zone = inputs["R_ZONES"][ids])
    return TimeSeriesOutput(name, index, values;
        annual = annual_sum(values, inputs), total = true, reconstruct = true, kwargs...)
end

@doc raw"""
    write_timeseries(path::AbstractString, setup::Dict, ts::TimeSeriesOutput)

Write a time-series output to the active [`OutputSink`](@ref).

With `TimeSeriesFormat` `csv` (the default) or `csv.gz`, uses GenX's transposed
layout: one column per series, with the `index` columns, `AnnualSum` and time
steps as rows. With `WriteOutputs: annual`, outputs that have an annual form are
written one row per series with `AnnualSum` and no time columns.

With `parquet` or DuckDB, uses the long layout:
- `<name>`: the key columns (the first `nkeys` columns of `index`), the time
  column (`ts.time_column`) and `Value`, one row per series and time step.
  Skipped with `WriteOutputs: annual` for outputs that have an annual form.
- `<name>_annual`: one row per series with all the `index` columns and
  `AnnualSum`, if the output has an `AnnualSum` or per-series attributes.
  Written in both `WriteOutputs` modes.
There is no `Total` row; it can be computed from the tables.

When `OutputFullTimeSeries` and `TimeDomainReduction` are on, also writes the
full-year reconstruction: to the `OutputFullTimeSeriesFolder` folder for files,
or as the view `<name>_full` in DuckDB.
"""
write_timeseries(path::AbstractString, setup::Dict, ts::TimeSeriesOutput) =
    write_timeseries(current_output_sink(), path, setup, ts)

wants_reconstruction(setup, ts) =
    ts.reconstruct && setup["OutputFullTimeSeries"] == 1 &&
    setup["TimeDomainReduction"] == 1

annual_only(setup, ts) = setup["WriteOutputs"] == "annual" && ts.annual_layout

function write_timeseries(sink::FileSink, path::AbstractString, setup::Dict,
        ts::TimeSeriesOutput)
    sink.timeseries_format == "parquet" && return write_timeseries_long(sink, path, setup, ts)
    compress = sink.timeseries_format == "csv.gz"
    filename = ts.name * (compress ? ".csv.gz" : ".csv")
    filepath = joinpath(path, filename)
    if annual_only(setup, ts)
        CSV.write(filepath, timeseries_wide_dataframe(ts; full = false); compress)
    else
        df = timeseries_wide_dataframe(ts; full = true)
        CSV.write(filepath, dftranspose(df, false); header = false, compress)
        if wants_reconstruction(setup, ts)
            write_full_time_series_reconstruction(path, setup, df, ts.name; compress)
            @info("Writing Full Time Series for $(ts.name)")
        end
    end
    return nothing
end

write_timeseries(sink::DuckDBSink, path::AbstractString, setup::Dict,
    ts::TimeSeriesOutput) = write_timeseries_long(sink, path, setup, ts)

function write_timeseries_long(sink::OutputSink, path::AbstractString, setup::Dict,
        ts::TimeSeriesOutput)
    if has_per_series_table(ts)
        write_long_table(sink, path, ts.name * "_annual", timeseries_annual_dataframe(ts))
    end
    annual_only(setup, ts) && return nothing
    write_long_table(sink, path, ts.name, timeseries_long_dataframe(ts))
    if wants_reconstruction(setup, ts)
        write_full_year_long(sink, path, setup, ts)
        @info("Writing Full Time Series for $(ts.name)")
    end
    return nothing
end

function write_full_year_long(sink::FileSink, path, setup, ts)
    steps = full_year_time_steps(tdr_period_map(path, setup)...)
    df = timeseries_long_dataframe(ts; values = ts.values[:, steps])
    folder = joinpath(path, setup["OutputFullTimeSeriesFolder"])
    write_long_table(sink, folder, ts.name, df)
end

# In DuckDB the full year is a view over the representative periods
function write_full_year_long(sink::DuckDBSink, path, setup, ts)
    if !sink.has_period_map
        steps = full_year_time_steps(tdr_period_map(path, setup)...)
        duckdb_write(sink.db, "full_year_time_index",
            DataFrame(Full_Time_Index = eachindex(steps), Time_Index = steps))
        sink.has_period_map = true
    end
    cols = join(sql_name.(key_names(ts)), ", ")
    duckdb_execute(sink.db, """
        CREATE OR REPLACE VIEW $(sql_name(ts.name * "_full")) AS
        SELECT $cols, f.Full_Time_Index AS Time_Index, s.Value
        FROM $(sql_name(ts.name)) s
        JOIN full_year_time_index f ON s.Time_Index = f.Time_Index
        """)
end

@doc raw"""
    timeseries_wide_dataframe(ts::TimeSeriesOutput; full::Bool)

One row per series: the `index` columns, then `AnnualSum` (if any), then one
column per time step (if `full`), followed by the `Total` row (if any).
"""
function timeseries_wide_dataframe(ts::TimeSeriesOutput; full::Bool)
    df = copy(ts.index)
    if !isnothing(ts.annual)
        df.AnnualSum = ts.annual
    end
    if full
        time_names = [Symbol(ts.time_prefix, t) for t in axes(ts.values, 2)]
        df = hcat(df, DataFrame(ts.values, time_names))
    end
    if ts.total !== false
        rows = ts.total === true ? axes(ts.values, 1) : ts.total
        total = Any["Total"]
        for col in eachcol(ts.index)[2:end]
            push!(total, eltype(col) <: Number ? zero(eltype(col)) : "")
        end
        if !isnothing(ts.annual)
            annual_total = sum(ts.annual[rows], init = 0.0)
            # annual-only files keep the AnnualSum column's element type
            push!(total, full ? annual_total : convert(eltype(ts.annual), annual_total))
        end
        if full
            append!(total, vec(sum(ts.values[rows, :], dims = 1, init = 0.0)))
        end
        df = vcat(df, DataFrame(permutedims(total), names(df)))
    end
    return df
end
