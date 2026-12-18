# Utilities to record the inputs used by time domain reduction (TDR) and to detect when they have
# changed, so that stale clustered inputs are not reused.

const TDR_HASH_FILENAME = "tdr_input_hashes.yml"
const TDR_SETTINGS_FILENAME = "time_domain_reduction_settings.yml"

# Time series files in the system folder that `cluster_inputs` reads (through `load_inputs`) and
# reduces. A file that is not present in the case is skipped.
const TDR_TIME_SERIES_FILES = [
    "Demand_data.csv",
    "Load_data.csv",
    "Generators_variability.csv",
    "Fuels_data.csv",
    "Vre_and_stor_solar_variability.csv",
    "Vre_and_stor_wind_variability.csv",
    "Hourly_matching_requirement.csv",
    "Market_price.csv",
    "Market_emissions.csv",
]

@doc raw"""
    compute_file_hash(filepath::AbstractString)

Return the SHA-256 hash of the file at `filepath` as a hexadecimal string, or `nothing` if the
file does not exist. The file is read as bytes, so any format (CSV, YAML, Parquet, gzip, ...)
can be hashed.
"""
function compute_file_hash(filepath::AbstractString)
    isfile(filepath) || return nothing
    return open(filepath) do io
        bytes2hex(sha256(io))
    end
end

@doc raw"""
    tdr_input_files(system_path::AbstractString, settings_path::AbstractString)

Return a `Dict` from file name to path of the inputs that time domain reduction reads for the case
or stage whose system folder is `system_path`: the time series files present in `system_path`
and `time_domain_reduction_settings.yml` in `settings_path`.
"""
function tdr_input_files(system_path::AbstractString, settings_path::AbstractString)
    files = Dict{String, String}()
    for filename in TDR_TIME_SERIES_FILES
        filepath = joinpath(system_path, filename)
        isfile(filepath) && (files[filename] = filepath)
    end
    tdr_settings_file = joinpath(settings_path, TDR_SETTINGS_FILENAME)
    isfile(tdr_settings_file) && (files[TDR_SETTINGS_FILENAME] = tdr_settings_file)
    return files
end

@doc raw"""
    compute_tdr_input_hashes(system_path::AbstractString, settings_path::AbstractString)

Return a `Dict` from file name to SHA-256 hash of the inputs given by
[`tdr_input_files`](@ref).
"""
function compute_tdr_input_hashes(system_path::AbstractString, settings_path::AbstractString)
    return Dict{String, String}(filename => compute_file_hash(filepath)
                                for (filename, filepath) in tdr_input_files(system_path, settings_path))
end

@doc raw"""
    save_tdr_hash_file(tdr_path::AbstractString, hashes::AbstractDict)

Write `hashes` to `tdr_input_hashes.yml` in the time domain reduction folder `tdr_path` and
return the path of the file.
"""
function save_tdr_hash_file(tdr_path::AbstractString, hashes::AbstractDict)
    mkpath(tdr_path)
    hash_file_path = joinpath(tdr_path, TDR_HASH_FILENAME)
    YAML.write_file(hash_file_path,
        Dict("created_at" => string(now()), "file_hashes" => Dict(hashes)))
    return hash_file_path
end

@doc raw"""
    load_tdr_hash_file(tdr_path::AbstractString)

Return the file hashes stored in `tdr_input_hashes.yml` in the time domain reduction folder
`tdr_path`, or `nothing` if the file does not exist or cannot be read.
"""
function load_tdr_hash_file(tdr_path::AbstractString)
    hash_file_path = joinpath(tdr_path, TDR_HASH_FILENAME)
    isfile(hash_file_path) || return nothing
    hash_data = try
        YAML.load_file(hash_file_path)
    catch e
        @warn "Could not read $hash_file_path: $e"
        return nothing
    end
    if !(hash_data isa AbstractDict) || !(get(hash_data, "file_hashes", nothing) isa AbstractDict)
        @warn "$hash_file_path does not contain a `file_hashes` entry."
        return nothing
    end
    return Dict{String, String}(string(k) => string(v) for (k, v) in hash_data["file_hashes"])
end

@doc raw"""
    write_tdr_input_hashes(path::AbstractString, settings_path::AbstractString, setup::Dict)

Record the hashes of the time domain reduction inputs of the case (or multi-stage stage) in
`path`, in the `TimeDomainReductionFolder` of `path`.
"""
function write_tdr_input_hashes(path::AbstractString, settings_path::AbstractString, setup::Dict)
    hashes = compute_tdr_input_hashes(joinpath(path, setup["SystemFolder"]), settings_path)
    return save_tdr_hash_file(joinpath(path, setup["TimeDomainReductionFolder"]), hashes)
end

@doc raw"""
    changed_tdr_inputs(path::AbstractString, settings_path::AbstractString, setup::Dict)

Compare the time domain reduction inputs of the case (or multi-stage stage) in `path` with the
hashes recorded when its `TimeDomainReductionFolder` was written. Return the sorted names of the
files that were changed, added or removed, or `nothing` if no hashes were recorded.
"""
function changed_tdr_inputs(path::AbstractString, settings_path::AbstractString, setup::Dict)
    stored = load_tdr_hash_file(joinpath(path, setup["TimeDomainReductionFolder"]))
    isnothing(stored) && return nothing
    current = compute_tdr_input_hashes(joinpath(path, setup["SystemFolder"]), settings_path)
    return sort!([filename for filename in union(keys(stored), keys(current))
                  if get(stored, filename, nothing) != get(current, filename, nothing)])
end

@doc raw"""
    time_domain_reduced_files_current(path::AbstractString, settings_path::AbstractString, setup::Dict)

Return `true` if the time domain reduced files of the case (or multi-stage stage) in `path` exist
and were created from its current inputs, so that they can be reused. Return `false`, after
printing the reason, if the inputs have changed or if no hashes of the inputs were recorded.
"""
function time_domain_reduced_files_current(path::AbstractString,
        settings_path::AbstractString,
        setup::Dict)
    tdr_path = joinpath(path, setup["TimeDomainReductionFolder"])
    time_domain_reduced_files_exist(tdr_path) || return false
    changed = changed_tdr_inputs(path, settings_path, setup)
    if isnothing(changed)
        println("$tdr_path has no record of the inputs it was created from ($TDR_HASH_FILENAME).")
        return false
    elseif !isempty(changed)
        println("Inputs changed since $tdr_path was created: $(join(changed, ", ")).")
        return false
    end
    return true
end

@doc raw"""
    reuse_time_domain_reduced_files(case::AbstractString, settings_path::AbstractString, setup::Dict)

Return `true` if time domain reduction can be skipped for `case` because the time domain reduced
files exist and were created from the current inputs: those of the case, or, in a multi-stage
case, those of every stage. `setup["MultiStageSettingsDict"]` must be set for a multi-stage case.
"""
function reuse_time_domain_reduced_files(case::AbstractString,
        settings_path::AbstractString,
        setup::Dict)
    if setup["MultiStage"] == 1
        num_stages = setup["MultiStageSettingsDict"]["NumStages"]
        return all(time_domain_reduced_files_current(joinpath(case, "inputs", "inputs_p$t"),
                       settings_path, setup) for t in 1:num_stages)
    end
    return time_domain_reduced_files_current(case, settings_path, setup)
end
