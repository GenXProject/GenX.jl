@doc raw"""
	write_nse(path::AbstractString, inputs::Dict, setup::Dict, EP::Model)

Function for reporting non-served energy for every model zone, time step and cost-segment.
"""
function write_nse(path::AbstractString, inputs::Dict, setup::Dict, EP::Model)
    T = inputs["T"]     # Number of time steps (hours)
    Z = inputs["Z"]     # Number of zones
    SEG = inputs["SEG"] # Number of demand curtailment segments
    # Non-served energy/demand curtailment by segment in each time step
    dfNse = DataFrame(Segment = repeat(1:SEG, outer = Z),
        Zone = repeat(1:Z, inner = SEG))
    nse = zeros(SEG * Z, T)
    scale_factor = setup["ParameterScale"] == 1 ? ModelScalingFactor : 1
    for z in 1:Z
        nse[((z - 1) * SEG + 1):(z * SEG), :] = value.(EP[:vNSE])[:, :, z] * scale_factor
    end

    write_timeseries(path, setup,
        TimeSeriesOutput("nse", dfNse, nse;
            annual = annual_sum(nse, inputs), total = true, reconstruct = true))
    return nothing
end
