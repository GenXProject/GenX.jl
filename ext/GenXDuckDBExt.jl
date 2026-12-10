module GenXDuckDBExt

using GenX
using DuckDB
using DataFrames

GenX.duckdb_open(file::AbstractString) = DuckDB.DB(file)

GenX.duckdb_close(db::DuckDB.DB) = close(db)

GenX.duckdb_execute(db::DuckDB.DB, sql::AbstractString) = (DuckDB.execute(db, sql); nothing)

GenX.duckdb_query(db::DuckDB.DB, sql::AbstractString) = DataFrame(DuckDB.execute(db, sql))

# Run `sql` with `df` registered as the view `_genx_df`
function with_registered(f, db::DuckDB.DB, df::DataFrame)
    view = "_genx_df"
    DuckDB.register_data_frame(db, df, view)
    try
        return f(view)
    finally
        DuckDB.unregister_data_frame(db, view)
    end
end

function GenX.duckdb_write(db::DuckDB.DB, name::AbstractString, df::DataFrame)
    with_registered(db, df) do view
        DuckDB.execute(db,
            "CREATE OR REPLACE TABLE $(GenX.sql_name(name)) AS SELECT * FROM $view")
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

function GenX.parquet_write(file::AbstractString, df::DataFrame)
    with_memory_db() do db
        with_registered(db, df) do view
            DuckDB.execute(db,
                "COPY (SELECT * FROM $view) TO $(sql_string(file)) (FORMAT PARQUET, COMPRESSION ZSTD)")
        end
    end
    return nothing
end

GenX.parquet_read(file::AbstractString) = with_memory_db() do db
    DataFrame(DuckDB.execute(db, "SELECT * FROM read_parquet($(sql_string(file)))"))
end

end # module GenXDuckDBExt
