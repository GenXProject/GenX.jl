function write_reg(path::AbstractString, inputs::Dict, setup::Dict, EP::Model)
    REG = inputs["REG"]
    scale_factor = setup["ParameterScale"] == 1 ? ModelScalingFactor : 1

    resources = inputs["RESOURCE_NAMES"][REG]
    zones = inputs["R_ZONES"][REG]
    # Regulation contributions for each resource in each time step
    reg = value.(EP[:vREG][REG, :].data) * scale_factor

    dfReg = DataFrame(Resource = resources, Zone = zones)
    write_timeseries(path, setup,
        TimeSeriesOutput("reg", dfReg, reg;
            annual = annual_sum(reg, inputs), total = true))
    return nothing
end
