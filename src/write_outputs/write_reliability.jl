@doc raw"""
	write_reliability(path::AbstractString, inputs::Dict, setup::Dict, EP::Model)

Function for reporting dual variable of maximum non-served energy constraint (shadow price of reliability constraint) for each model zone and time step.
"""
function write_reliability(path::AbstractString, inputs::Dict, setup::Dict, EP::Model)
    T = inputs["T"]     # Number of time steps (hours)
    Z = inputs["Z"]     # Number of zones

    # reliability: Dual variable of maximum NSE constraint = shadow value of reliability constraint
    dfReliability = DataFrame(Zone = 1:Z)
    # Dividing dual variable for each hour with corresponding hourly weight to retrieve marginal cost of generation
    scale_factor = setup["ParameterScale"] == 1 ? ModelScalingFactor : 1
    reliability = transpose(dual.(EP[:cMaxNSE]) ./ inputs["omega"] * scale_factor)

    write_timeseries(path, setup,
        TimeSeriesOutput("reliability", dfReliability, reliability; reconstruct = true))
end
