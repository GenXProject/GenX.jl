function write_start(path, inputs, setup, EP)
    _write_ucommit_var(path, inputs, setup, EP, :vSTART, "start")
end

function write_commit(path, inputs, setup, EP)
    _write_ucommit_var(path, inputs, setup, EP, :vCOMMIT, "commit")
end

function write_shutdown(path, inputs, setup, EP)
    _write_ucommit_var(path, inputs, setup, EP, :vSHUT, "shutdown")
end

function _write_ucommit_var(path, inputs, setup, EP, var, filename)
    COMMIT, data = _eval_ucommit_var(inputs, EP, var)
    write_timeseries(path, setup, resource_timeseries(filename, inputs, COMMIT, data))
end

function _eval_ucommit_var(inputs::Dict, EP::Model, var::Symbol)
    COMMIT = inputs["COMMIT"]
    data = value.(EP[var][COMMIT, :].data)
    return COMMIT, data
end
