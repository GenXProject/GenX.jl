function write_rsv(path::AbstractString, inputs::Dict, setup::Dict, EP::Model)
    T = inputs["T"]     # Number of time steps (hours)
    RSV = inputs["RSV"]
    scale_factor = setup["ParameterScale"] == 1 ? ModelScalingFactor : 1

    resources = inputs["RESOURCE_NAMES"][RSV]
    zones = inputs["R_ZONES"][RSV]
    rsv = value.(EP[:vRSV][RSV, :].data) * scale_factor

    dfRsv = DataFrame(Resource = resources, Zone = zones)
    annual = annual_sum(rsv, inputs)
    n_rsv = length(RSV)

    if setup["WriteOutputs"] != "annual"
        # unmet reserve requirement is reported as an extra series, excluded from the total
        unmet_vec = value.(EP[:vUNMET_RSV]) * scale_factor
        push!(dfRsv, ("unmet", 0))
        rsv = vcat(rsv, transpose(unmet_vec))
        annual = vcat(annual, sum(unmet_vec))
    end
    write_timeseries(path, setup,
        TimeSeriesOutput("reserves", dfRsv, rsv; annual = annual, total = 1:n_rsv))
end
