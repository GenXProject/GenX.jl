function write_transmission_losses(path::AbstractString,
        inputs::Dict,
        setup::Dict,
        EP::Model)
    T = inputs["T"]     # Number of time steps (hours)
    L = inputs["L"]     # Number of transmission lines
    LOSS_LINES = inputs["LOSS_LINES"]
    # Power losses for transmission between zones at each time step
    tlosses = zeros(L, T)
    tlosses[LOSS_LINES, :] = value.(EP[:vTLOSS][LOSS_LINES, :])
    if setup["ParameterScale"] == 1
        tlosses[LOSS_LINES, :] *= ModelScalingFactor
    end

    # Fold expanded lines back to original corridors (identity when no discrete-build rebuild).
    corridors, tlosses = fold_lines_to_corridors(inputs, tlosses)
    dfTLosses = DataFrame(Line = corridors)

    write_timeseries(path, setup,
        TimeSeriesOutput("tlosses", dfTLosses, tlosses;
            annual = annual_sum(tlosses, inputs), total = true, reconstruct = true))
    return nothing
end
