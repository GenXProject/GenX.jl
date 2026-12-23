@doc raw"""
	write_hourly_matching_prices(path::AbstractString, inputs::Dict, setup::Dict, EP::Model)

Function for reporting the shadow price of each hourly matching constraint in each timestep.
GenX will print this file only when an hourly matching requirement is modeled and the shadow price can be obtained form the solver.
Each column corresponds to an hourly matching constraint, and each row corresponds to a timestep.
"""
function write_hourly_matching_prices(path::AbstractString,
        inputs::Dict,
        setup::Dict,
        EP::Model)
    nHM = inputs["nHM"]     # Number of hourly matching constraints
    scale_factor = setup["ParameterScale"] == 1 ? ModelScalingFactor : 1

    # Dividing dual variable for each hour with corresponding hourly weight to retrieve marginal cost of the constraint
    price = dual.(EP[:cHourlyMatching]) ./ inputs["omega"] * scale_factor # The unit is $/MWh

    # one series per constraint; the column has always been labelled "Zone"
    write_timeseries(path, setup,
        TimeSeriesOutput("hourly_matching_prices", DataFrame(Zone = 1:nHM), transpose(price)))
    return nothing
end
