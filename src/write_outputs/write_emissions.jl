@doc raw"""
	write_emissions(path::AbstractString, inputs::Dict, setup::Dict, EP::Model)

Function for reporting time-dependent CO$_2$ emissions by zone.

"""
function write_emissions(path::AbstractString, inputs::Dict, setup::Dict, EP::Model)
    Z = inputs["Z"]     # Number of zones

    scale_factor = setup["ParameterScale"] == 1 ? ModelScalingFactor : 1

    dfEmissions = DataFrame(Zone = 1:Z)
    linear_model = (setup["WriteShadowPrices"] == 1 || setup["UCommit"] == 0 ||
                    (setup["UCommit"] == 2 && (setup["OperationalReserves"] == 0 ||
                      (setup["OperationalReserves"] > 0 && inputs["pDynamic_Contingency"] == 0))))
    if linear_model && setup["CO2Cap"] >= 1
        # Dual variable of CO2 constraint = shadow price of CO2
        tempCO2Price = zeros(Z, inputs["NCO2Cap"])
        if has_duals(EP) == 1
            for cap in 1:inputs["NCO2Cap"]
                for z in findall(x -> x == 1, inputs["dfCO2CapZones"][:, cap])
                    tempCO2Price[z, cap] = (-1) *
                                           dual.(EP[:cCO2Emissions_systemwide])[cap]
                    # when scaled, The objective function is in unit of Million US$/kton, thus k$/ton, to get $/ton, multiply 1000
                    tempCO2Price[z, cap] *= scale_factor
                end
            end
        end
        for cap in 1:inputs["NCO2Cap"]
            dfEmissions[!, Symbol("CO2_Price_$cap")] = tempCO2Price[:, cap]
        end
    end

    # CO2 emissions by zone
    emissions_by_zone = value.(EP[:eTotalEmissionsByZone])
    annual = [sum(inputs["omega"] .* emissions_by_zone[i, :]) * scale_factor for i in 1:Z]

    write_timeseries(path, setup,
        TimeSeriesOutput("emissions", dfEmissions, emissions_by_zone * scale_factor;
            nkeys = 1, annual = annual, total = true,
            # the full-year reconstruction has only been written for non-linear models
            reconstruct = !linear_model))
    return nothing
end
