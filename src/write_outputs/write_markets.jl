@doc raw"""
    write_market(path::AbstractString, inputs::Dict, setup::Dict, EP::AbstractModel)

Generates market activity outputs (buy and sell) for each model zone and time step.

This function writes the time series and annual summary of market purchases and sales
for each zone. Results are saved in `market.csv` under the provided output path.

# Arguments
- `path::AbstractString`: Output directory path.
- `inputs::Dict`: Dictionary containing model inputs including zone info and weights.
- `setup::Dict`: Model settings including scaling and output format options.
- `EP::AbstractModel`: JuMP model containing market variables.

Only zones listed in `MZ` (market-active zones) will report non-zero values. The last entry,
`Net_Purchase`, is the system-wide net market purchase (total purchases minus total sales) in
each time step; a negative value means the system is a net seller to the market.
"""
function write_market(path::AbstractString, inputs::Dict, setup::Dict, EP::AbstractModel)
    Z = inputs["Z"]
    T = inputs["T"]
    buy, sell = zeros(Float64, Z, T), zeros(Float64, Z, T)
    for m in inputs["MZ"]
        buy[m, :] = value.(EP[:vMBUY][m, :])
        sell[m, :] = value.(EP[:vMSELL][m, :])
    end
    write_market(path, inputs, setup, buy, sell)
end

@doc raw"""
    write_market(path::AbstractString, inputs::Dict, setup::Dict, buy::AbstractMatrix, sell::AbstractMatrix)

Write `market.csv` from the market purchases `buy` and sales `sell`, each a ``Z \times T`` matrix
in model units (zeros for zones without a market). Used directly by the Benders output writer,
which assembles these matrices from the subproblems.
"""
function write_market(path::AbstractString, inputs::Dict, setup::Dict,
        buy::AbstractMatrix, sell::AbstractMatrix)
    Z = inputs["Z"]
    T = inputs["T"]
    w = inputs["omega"]
    scale_factor = setup["ParameterScale"] == 1 ? ModelScalingFactor : 1

    # Purchases in every zone, then sales
    names = vcat(["Market_Buy_$z" for z in 1:Z], ["Market_Sell_$z" for z in 1:Z])
    markets = vcat(Matrix{Float64}(buy), Matrix{Float64}(sell)) .* scale_factor

    # Net purchases across all zones (buy - sell), written as a last row in place of
    # the generic "Total" row, which would add purchases and sales together
    net_ts = vec(sum(markets[1:Z, :], dims = 1) .- sum(markets[(Z + 1):(2Z), :], dims = 1))
    net_annual = sum(net_ts .* w)

    # The first CSV column has always been labelled "Market" in the annual file and
    # "Resource" in the full time series. The long layout always uses "Market".
    key = long_layout_active() || setup["WriteOutputs"] == "annual" ? :Market : :Resource
    index = DataFrame(key => [names; "Net_Purchase"], :Zone => [1:Z; 1:Z; 0])
    write_timeseries(path, setup,
        TimeSeriesOutput("market", index, vcat(markets, permutedims(net_ts));
            annual = [markets * w; net_annual], reconstruct = true))

    return nothing
end
