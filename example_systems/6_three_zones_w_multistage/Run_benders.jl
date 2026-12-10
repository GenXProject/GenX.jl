###############################################################################
# Run Example 6 (Three Zones, multi-stage) using Benders decomposition.
# Myopic or perfect foresight, as set by Myopic in settings/multi_stage_settings.yml.
# Uses Gurobi if available, otherwise falls back to HiGHS.
###############################################################################

using GenX

const _OPTIMIZER = try
    using Gurobi
    Gurobi.Optimizer
catch
    @warn "Gurobi is not available; using HiGHS instead."
    using HiGHS
    HiGHS.Optimizer
end

const _CASE = dirname(@__FILE__)
const _SETTINGS_DIR = joinpath(_CASE, "settings")
const _MAIN_SETTINGS = joinpath(_SETTINGS_DIR, "genx_settings.yml")
const _BENDERS_SETTINGS = joinpath(_SETTINGS_DIR, "genx_benders_settings.yml")
const _BACKUP = _MAIN_SETTINGS * ".bak"

cp(_MAIN_SETTINGS, _BACKUP; force = true)
cp(_BENDERS_SETTINGS, _MAIN_SETTINGS; force = true)

try
	run_genx_case!(_CASE, _OPTIMIZER)
finally
	cp(_BACKUP, _MAIN_SETTINGS; force = true)
	rm(_BACKUP; force = true)
end
