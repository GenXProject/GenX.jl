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

    # The unmet reserve requirement is reported as an extra series, excluded from the total.
    # The CSV layout keeps its historical form: only in full mode, with an unweighted sum.
    # The long layout always has it, with the weighted sum used for the shortfall penalty.
    long = long_layout_active()
    if long || setup["WriteOutputs"] != "annual"
        unmet_vec = value.(EP[:vUNMET_RSV]) * scale_factor
        push!(dfRsv, ("unmet", 0))
        rsv = vcat(rsv, transpose(unmet_vec))
        annual = vcat(annual, long ? dot(unmet_vec, inputs["omega"]) : sum(unmet_vec))
    end
    write_timeseries(path, setup,
        TimeSeriesOutput("reserves", dfRsv, rsv; annual = annual, total = 1:n_rsv))
end
