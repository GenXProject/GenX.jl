function default_settings()
    Dict{Any, Any}("PrintModel" => 0,
        "OverwriteResults" => 0,
        "NetworkExpansion" => 0,
        "Trans_Loss_Segments" => 1,
        "OperationalReserves" => 0,
        "EnergyShareRequirement" => 0,
        "CapacityReserveMargin" => 0,
        "CO2Cap" => 0,
        "StorageLosses" => 1,
        "LDSAdditionalConstraints" => 1,
        "VirtualChargeDischargeCost" => 1,  # $/MWh
        "MinCapReq" => 0,
        "MaxCapReq" => 0,
        "ParameterScale" => 0,
        "WriteShadowPrices" => 0,
        "UCommit" => 0,
        "TimeDomainReduction" => 0,
        "TimeDomainReductionFolder" => "TDR_results",
        "OutputFullTimeSeries" => 0,
        "OutputFullTimeSeriesFolder" => "Full_TimeSeries",
        "OutputSink" => "files",
        "TimeSeriesFormat" => "csv",
        "ModelingToGenerateAlternatives" => 0,
        "ModelingtoGenerateAlternativeSlack" => 0.1,
        "MGAAnnualGeneration" => 0,
        "MultiStage" => 0,
        "MethodofMorris" => 0,
        "IncludeLossesInESR" => 0,
        "HydrogenMinimumProduction" => 0,
        "EnableJuMPStringNames" => false,
        "EnableJuMPDirectModel" => true,
        "HourlyMatchingRequirement" => 0,
        "DC_OPF" => 0,
        "WriteOutputs" => "full",
        "ComputeConflicts" => 0,
        "StorageVirtualDischarge" => 1,
        "ResourcesFolder" => "resources",
        "ResourcePoliciesFolder" => "policy_assignments",
        "SystemFolder" => "system",
        "PoliciesFolder" => "policies",
        "Benders" => 0,
        "ObjScale" => 1,
        "LDES_Feasible" => 0,
        "DiscreteInvestments" => 0,
        "Bilinear_DC_OPF" => 0,
        "Markets" => 0,
        "MarketDualFlow" => 1 # Allows simultaneous market purchase and sale in the same time step; set to 0 to enforce exclusive buy/sell (MILP).
        )
end

@doc raw"""
    configure_settings(settings_path::String, output_settings_path::String)

Reads in the settings from the `genx_settings.yml` and `output_settings.yml` YAML files and
merges them with the default settings. It then validates the settings and returns the
settings dictionary.

# Arguments
- `settings_path::String`: The path to the settings YAML file.
- `output_settings_path::String`: The path to the output settings YAML file.

# Returns
- `settings::Dict`: The settings dictionary.
"""
function configure_settings(settings_path::String, output_settings_path::String)
    println("\nConfiguring Settings")
    model_settings = YAML.load(open(settings_path))

    settings = default_settings()
    merge!(settings, model_settings)

    output_settings = configure_writeoutput(output_settings_path, settings)
    settings["WriteOutputsSettingsDict"] = output_settings

    validate_settings!(settings)
    return settings
end

function validate_settings!(settings::Dict{Any, Any})
    # Check for any settings combinations that are not allowed.
    # If we find any then make a response and issue a note to the user.

    # make WriteOutputs setting lowercase and check for valid value
    settings["WriteOutputs"] = lowercase(settings["WriteOutputs"])
    @assert settings["WriteOutputs"] ∈ ["annual", "full"]

    settings["OutputSink"] = lowercase(string(settings["OutputSink"]))
    settings["OutputSink"] ∈ OUTPUT_SINKS ||
        error("OutputSink must be one of $(join(OUTPUT_SINKS, ", ")); got $(settings["OutputSink"])")
    settings["TimeSeriesFormat"] = lowercase(string(settings["TimeSeriesFormat"]))
    settings["TimeSeriesFormat"] ∈ TIMESERIES_FORMATS ||
        error("TimeSeriesFormat must be one of $(join(TIMESERIES_FORMATS, ", ")); got $(settings["TimeSeriesFormat"])")
    check_output_settings(settings)

    if "OperationWrapping" in keys(settings)
        @warn """The behavior of the TimeDomainReduction and OperationWrapping
        settings have changed recently. OperationWrapping has been removed,
        and is ignored. The relevant behavior is now controlled by TimeDomainReduction.
        Please see the Methods page in the documentation.""" maxlog=1
    end

    if haskey(settings, "Reserves")
        Base.depwarn("""The Reserves setting has been deprecated. Please use the
        OperationalReserves setting instead.""",
            :validate_settings!, force = true)
        settings["OperationalReserves"] = settings["Reserves"]
        delete!(settings, "Reserves")
    end

    if settings["EnableJuMPStringNames"] == 0 && settings["ComputeConflicts"] == 1
        @warn """EnableJuMPStringNames is turned off but ComputeConflicts is on. Computing 
        conflicts requires JuMP string names. Resetting EnableJuMPStringNames to 1 """
        settings["EnableJuMPStringNames"] = 1
    end

    if settings["Bilinear_DC_OPF"] == 1 && settings["DC_OPF"] == 0
        @warn """The Bilinear_DC_OPF setting is only relevant when DC_OPF = 1.
        Setting DC_OPF = 1 to enable Bilinear_DC_OPF."""
        settings["DC_OPF"] = 1
    end
end

function default_writeoutput()
    Dict{String, Bool}("WriteCosts" => true,
        "WriteCapacity" => true,
        "WriteCapacityValue" => true,
        "WriteCapacityFactor" => true,
        "WriteCharge" => true,
        "WriteChargingCost" => true,
        "WriteCO2" => true,
        "WriteCO2Cap" => true,
        "WriteCommit" => true,
        "WriteCurtailment" => true,
        "WriteEmissions" => true,
        "WriteEnergyRevenue" => true,
        "WriteESRPrices" => true,
        "WriteESRRevenue" => true,
        "WriteFuelConsumption" => true,
        "WriteFusion" => true,
        "WriteHourlyMatchingPrices" => true,
        "WriteHourlyMatchingRevenue" => true,
        "WriteHourlyMatchingSlack" => true,
        "WriteHydrogenPrices" => true,
        "WriteMaintenance" => true,
        "WriteMaxCapReq" => true,
        "WriteMinCapReq" => true,
        "WriteNetRevenue" => true,
        "WriteNSE" => true,
        "WriteNWExpansion" => true,
        "WriteOpWrapLDSdStor" => true,
        "WriteOpWrapLDSStorInit" => true,
        "WritePower" => true,
        "WritePowerBalance" => true,
        "WritePrice" => true,
        "WriteReg" => true,
        "WriteReliability" => true,
        "WriteReserveMargin" => true,
        "WriteReserveMarginRevenue" => true,
        "WriteReserveMarginSlack" => true,
        "WriteReserveMarginWithWeights" => true,
        "WriteRsv" => true,
        "WriteShutdown" => true,
        "WriteStart" => true,
        "WriteStatus" => true,
        "WriteStorage" => true,
        "WriteStorageDual" => true,
        "WriteSubsidyRevenue" => true,
        "WriteTimeWeights" => true,
        "WriteTransmissionFlows" => true,
        "WriteTransmissionLosses" => true,
        "WriteVirtualDischarge" => true,
        "WriteVREStor" => true,
        "WriteAngles" => true)
end

function configure_writeoutput(output_settings_path::String, settings::Dict)
    writeoutput = default_writeoutput()

    # don't write files with hourly data if settings["WriteOutputs"] == "annual"
    if settings["WriteOutputs"] == "annual"
        writeoutput["WritePrice"] = false
        writeoutput["WriteReliability"] = false
        writeoutput["WriteStorage"] = false
        writeoutput["WriteStorageDual"] = false
        writeoutput["WriteTimeWeights"] = false
        writeoutput["WriteCapacityValue"] = false
        writeoutput["WriteReserveMargin"] = false
        writeoutput["WriteReserveMarginWithWeights"] = false
        writeoutput["WriteAngles"] = false
        writeoutput["WriteTransmissionFlows"] = false
    end

    # read in YAML file if provided
    if isfile(output_settings_path)
        model_writeoutput = YAML.load(open(output_settings_path))
        merge!(writeoutput, model_writeoutput)
    end
    return writeoutput
end

function default_settings_multistage()
    Dict{Any, Any}("NumStages" => 3,
        "StageLengths" => [10, 10, 10],
        "DiscountRate" => 0.045,
        "ConvergenceTolerance" => 0.01,
        "Myopic" => 1,
        "WriteIntermittentOutputs" => 0)
end

"""
    resolve_discount_rate_setting!(model_settings::Dict, settings_path::String)

Accept the former name `WACC` for the general discount rate.

The setting was called `WACC`, which collided with the per-resource `WACC`
column of `Resource_multistage_data.csv`: the first is the planner's time value
of money, the second a technology's cost of capital. They were never the same
quantity. The setting is now `DiscountRate`; `WACC` is still read so existing
cases keep working, with a warning.
"""
function resolve_discount_rate_setting!(model_settings::Dict, settings_path::String)
    haskey(model_settings, "WACC") || return nothing
    if haskey(model_settings, "DiscountRate")
        error("$settings_path sets both DiscountRate and WACC. WACC is the " *
              "former name for the same setting, so keep DiscountRate and " *
              "remove WACC.")
    end
    @warn "$settings_path uses WACC for the general discount rate. That " *
          "setting is now called DiscountRate; WACC still works but will be " *
          "removed. Note the per-resource WACC column is a different quantity."
    model_settings["DiscountRate"] = pop!(model_settings, "WACC")
    return nothing
end

@doc raw"""
    configure_settings_multistage(settings_path::String)

Reads in the settings from the `multi_stage_settings.yml` YAML file and
merges them with the default multistage settings. It then returns the
settings dictionary.

# Arguments
- `settings_path::String`: The path to the multistage settings YAML file.

# Returns
- `settings::Dict`: The multistage settings dictionary.
"""
function configure_settings_multistage(settings_path::String)
    println("Configuring Multistage Settings")
    model_settings = isfile(settings_path) ? YAML.load(open(settings_path)) : Dict{Any, Any}()
    resolve_discount_rate_setting!(model_settings, settings_path)

    settings = default_settings_multistage()
    merge!(settings, model_settings)

    validate_multistage_settings!(settings)
    return settings
end

function validate_multistage_settings!(settings::Dict{Any, Any})
    # Check for any settings combinations that are not allowed.
    # If we find any then make a response and issue a note to the user.

    if settings["Myopic"] == 0 && settings["WriteIntermittentOutputs"] == 1
        msg = "WriteIntermittentOutputs is not supported for non-myopic multistage models." *
              " Setting WriteIntermittentOutputs to 0 in the multistage settings."
        @warn msg
        settings["WriteIntermittentOutputs"] = 0
    end
end
