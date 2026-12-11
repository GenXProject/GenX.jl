function write_reserve_margin_slack(path::AbstractString,
        inputs::Dict,
        setup::Dict,
        EP::Model)
    NCRM = inputs["NCapacityReserveMargin"]
    T = inputs["T"]     # Number of time steps (hours)
    dfResMar_slack = DataFrame(CRM_Constraint = [Symbol("CapRes_$res") for res in 1:NCRM],
        AnnualSum = value.(EP[:eCapResSlack_Year]),
        Penalty = value.(EP[:eCCapResSlack]))

    if setup["ParameterScale"] == 1
        dfResMar_slack.AnnualSum .*= ModelScalingFactor # Convert GW to MW
        dfResMar_slack.Penalty .*= ModelScalingFactor^2 # Convert Million $ to $
    end

    temp_ResMar_slack = value.(EP[:vCapResSlack])
    if setup["ParameterScale"] == 1
        temp_ResMar_slack .*= ModelScalingFactor # Convert GW to MW
    end
    # AnnualSum (the weighted annual slack) and Penalty are per-constraint columns: the CSV
    # keeps them in this order, and the long layout writes them to the "_annual" table.
    write_timeseries(path, setup,
        TimeSeriesOutput("ReserveMargin_slack_and_penalties", dfResMar_slack,
            temp_ResMar_slack; nkeys = 1, annual_layout = true))
    return nothing
end
