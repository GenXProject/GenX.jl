module TestMarkets

using Test

include(joinpath(@__DIR__, "utilities.jl"))

# Three zones, four representative periods of 6 hours. Only zone 1 (MA) trades with the
# market, and the mass-based CO2 cap of every zone binds.
const test_path = "markets"
const obj_true = 7093.44220

genx_setup = Dict("NetworkExpansion" => 1,
    "Trans_Loss_Segments" => 1,
    "CO2Cap" => 1,
    "StorageLosses" => 1,
    "MinCapReq" => 1,
    "ParameterScale" => 1,
    "UCommit" => 2,
    "Markets" => 1)

EP, inputs, _ = redirect_stdout(devnull) do
    run_genx_case_testing(test_path, genx_setup)
end
settings = merge(GenX.default_settings(), genx_setup)

T, Z, MZ = inputs["T"], inputs["Z"], inputs["MZ"]
ω = inputs["omega"]
buy = [value(EP[:vMBUY][m, t]) for m in MZ, t in 1:T]
sell = [value(EP[:vMSELL][m, t]) for m in MZ, t in 1:T]

@testset "Objective" begin
    obj_test = objective_value(EP)
    optimal_tol = get_attribute(EP, "ipm_optimality_tolerance") * obj_test
    test_result = @test obj_test≈obj_true atol=optimal_tol
    write_testlog(test_path, round_from_tol!(obj_test, optimal_tol),
        round_from_tol!(optimal_tol, optimal_tol), test_result)

    # Same model without parameter scaling: objective in $ instead of million $
    EP0, _, _ = redirect_stdout(devnull) do
        run_genx_case_testing(test_path, merge(genx_setup, Dict("ParameterScale" => 0)))
    end
    @test objective_value(EP0) / 1e6≈obj_test rtol=1e-4
end

@testset "Market variables and limits" begin
    @test MZ == [1]
    # The case exercises both directions
    @test sum(ω[t] * buy[1, t] for t in 1:T) > 0
    @test sum(ω[t] * sell[1, t] for t in 1:T) > 0
    m = 1
    for t in 1:T
        @test buy[1, t] <= inputs["Mrkt_Max_Buy"][m] + 1e-6
        @test sell[1, t] <= inputs["Mrkt_Max_Sell"][m] + 1e-6
        # Sales are limited by the zone's generation plus its net imports, less its losses
        @test sell[1, t] <= value(EP[:eMaxMarketExportByZone][m, t]) -
                            value(EP[:eNet_Export_Flows][m, t]) -
                            value(EP[:eLosses_By_Zone][m, t]) + 1e-6
    end
end

@testset "Import emissions" begin
    # Purchases add the market's CO2 rate to the zone's emissions; other zones are unchanged
    for z in 1:Z, t in 1:T
        import_co2 = value(EP[:eTotalEmissionsByZone][z, t]) - value(EP[:eEmissionsByZone][z, t])
        expected = z in MZ ? inputs["Market_CO2_tons_MWh"][z, t] * buy[findfirst(==(z), MZ), t] : 0.0
        @test import_co2≈expected atol=1e-6
    end
    # The cap constrains emissions including imports
    for cap in 1:inputs["NCO2Cap"]
        zones = findall(==(1), inputs["dfCO2CapZones"][:, cap])
        emitted = sum(ω[t] * value(EP[:eTotalEmissionsByZone][z, t]) for z in zones, t in 1:T)
        @test emitted <= sum(inputs["dfMaxCO2"][z, cap] for z in zones) * (1 + 1e-6)
    end
end

@testset "Market outputs" begin
    scale = settings["ParameterScale"] == 1 ? GenX.ModelScalingFactor : 1.0
    mktempdir() do path
        # costs.csv: market rows, and cTotal equal to the objective
        GenX.write_costs(path, inputs, settings, EP)
        costs = CSV.read(joinpath(path, "costs.csv"), DataFrame)
        row(k) = costs[findfirst(==(k), costs.Costs), :]
        @test row("Total cost").Total≈objective_value(EP) * scale^2 rtol=1e-6
        @test row("Market purchase costs").Total≈value(EP[:eTotalCMarketBuy]) * scale^2 rtol=1e-6
        @test row("Market sales revenue").Total≈value(EP[:eTotalCMarketSell]) * scale^2 rtol=1e-6
        @test row("Market sales revenue").Total < 0
        for k in ("Market purchase costs", "Market sales revenue")
            @test sum(row(k)[Symbol("Zone$z")] for z in 1:Z)≈row(k).Total rtol=1e-9
            @test all(row(k)[Symbol("Zone$z")] == 0 for z in 1:Z if !(z in MZ))
        end

        # market.csv: annual purchases and sales of zone 1, and the system-wide net purchase
        GenX.write_market(path, inputs, settings, EP)
        mk = CSV.read(joinpath(path, "market.csv"), DataFrame; header = false)
        cols = string.(collect(mk[1, 2:end]))
        annual = Dict(c => parse(Float64, string(v)) for (c, v) in zip(cols, collect(mk[3, 2:end])))
        buy_mwh = sum(ω[t] * buy[1, t] for t in 1:T) * scale
        sell_mwh = sum(ω[t] * sell[1, t] for t in 1:T) * scale
        @test annual["Market_Buy_1"]≈buy_mwh rtol=1e-6
        @test annual["Market_Sell_1"]≈sell_mwh rtol=1e-6
        @test annual["Net_Purchase"]≈buy_mwh - sell_mwh rtol=1e-6

        # power_balance.csv: market rows for zone 1
        GenX.write_power_balance(path, inputs, settings, EP)
        pb = CSV.read(joinpath(path, "power_balance.csv"), DataFrame; header = false)
        comp, zone = string.(collect(pb[1, 2:end])), string.(collect(pb[2, 2:end]))
        hourly = Matrix{Float64}(parse.(Float64, string.(Matrix(pb[4:end, 2:end]))))
        ibuy = findfirst((comp .== "Market_Buy") .& (zone .== "1"))
        isell = findfirst((comp .== "Market_Sell") .& (zone .== "1"))
        @test hourly[:, ibuy]≈buy[1, :] .* scale rtol=1e-6
        @test hourly[:, isell]≈-sell[1, :] .* scale rtol=1e-6

        # power_balance.csv: the transmission row reports net imports into the zone
        @test !any(comp .== "Transmission_NetExport")
        inetimp = findfirst((comp .== "Transmission_NetImport") .& (zone .== "1"))
        @test inetimp !== nothing
        net_export = value.(EP[:eNet_Export_Flows][1, :])
        @test hourly[:, inetimp]≈-net_export .* scale rtol=1e-6
    end
end

end # module TestMarkets
