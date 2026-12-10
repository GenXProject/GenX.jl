module TestAsymmetricTransmission

# Tests for transmission lines with different capacities (and percentage losses) in each direction.
#
# The optional Network.csv columns Line_Max_Flow_Reverse_MW and Line_Loss_Percentage_Reverse give
# the capacity and loss for flows from End_Zone to Start_Zone. A missing column or blank cell means
# the reverse value equals the forward one. Expansion adds the same capacity in both directions at a
# single cost, so a line's reverse capacity is always its forward capacity plus a fixed offset.
#
# Most cases here copy an existing test system to a temporary folder and add the reverse columns,
# rather than adding new fixture folders.

using Test
using CSV, DataFrames

include(joinpath(@__DIR__, "utilities.jl"))

const THREE_ZONES = joinpath(@__DIR__, "three_zones")
const DCOPF_EXPANSION = joinpath(@__DIR__, "DCOPF_expansion")
const MS_ANALYTICAL = joinpath(@__DIR__, "multi_stage_analytical")

# Same settings and reference objective as test_threezones.jl
const THREE_ZONES_SETUP = Dict("NetworkExpansion" => 1,
    "Trans_Loss_Segments" => 1,
    "CO2Cap" => 2,
    "StorageLosses" => 1,
    "MinCapReq" => 1,
    "ParameterScale" => 1,
    "UCommit" => 2)
const THREE_ZONES_OBJ = 6960.20855

"Copy a test case to a new temporary folder and return the copy's path."
function copy_case(src::AbstractString)
    dst = joinpath(mktempdir(), basename(src))
    cp(src, dst)
    return dst
end

"Network.csv rows that describe a line (the others only list zones)."
line_rows(df) = findall(!ismissing, df.Network_Lines)

"""
Set a per-line column of `system/Network.csv` in `case`. `values` has one entry per line; use
`missing` for a blank cell.
"""
function set_line_column!(case::AbstractString, col::AbstractString, values::AbstractVector)
    path = joinpath(case, "system", "Network.csv")
    df = CSV.read(path, DataFrame)
    rows = line_rows(df)
    @assert length(values) == length(rows)
    newcol = Vector{Any}(missing, nrow(df))
    newcol[rows] = values
    df[!, col] = newcol
    CSV.write(path, df)
    return df
end

network_line_column(case, col) = begin
    df = CSV.read(joinpath(case, "system", "Network.csv"), DataFrame)
    df[line_rows(df), col]
end

function settings_with(setup::Dict)
    settings = GenX.default_settings()
    merge!(settings, setup)
    return settings
end

quiet(f) = redirect_stdout(f, devnull)

@testset "Optional per-line columns" begin
    # Three zones but only two lines, so the line columns have a trailing blank row
    df = DataFrame(Network_zones = ["z1", "z2", "z3"],
        Network_Lines = [1, 2, missing],
        Line_Max_Flow_Reverse_MW = [5.0, missing, missing])
    @test GenX.optional_line_floats(df, :Line_Max_Flow_Reverse_MW, [10.0, 20.0]) == [5.0, 20.0]
    # A missing column falls back to the default for every line
    @test GenX.optional_line_floats(df, :Line_Loss_Percentage_Reverse, [0.1, 0.2]) == [0.1, 0.2]
end

@testset "Reverse columns equal to forward match the symmetric model" begin
    case = copy_case(THREE_ZONES)
    set_line_column!(case, "Line_Max_Flow_Reverse_MW",
        network_line_column(case, "Line_Max_Flow_MW"))
    set_line_column!(case, "Line_Loss_Percentage_Reverse",
        network_line_column(case, "Line_Loss_Percentage"))

    EP, inputs, _ = quiet(() -> run_genx_case_testing(case, THREE_ZONES_SETUP))
    @test isempty(inputs["ASYMMETRIC_LINES"])
    @test all(iszero, inputs["pTrans_Reverse_Offset"])
    tol = get_attribute(EP, "ipm_optimality_tolerance") * objective_value(EP)
    @test objective_value(EP)≈THREE_ZONES_OBJ atol=tol
end

@testset "Asymmetric capacity and losses" begin
    case = copy_case(THREE_ZONES)
    fwd_cap = network_line_column(case, "Line_Max_Flow_MW")
    fwd_loss = network_line_column(case, "Line_Loss_Percentage")
    # Line 1 has a lower reverse capacity; line 2 leaves it blank (same as forward).
    set_line_column!(case, "Line_Max_Flow_Reverse_MW", [500.0, missing])
    # Line 2 has a higher reverse loss; line 1 leaves it blank (same as forward).
    set_line_column!(case, "Line_Loss_Percentage_Reverse", [missing, 0.05])

    EP, inputs, _ = quiet(() -> run_genx_case_testing(case, THREE_ZONES_SETUP))
    @test termination_status(EP) == JuMP.MOI.OPTIMAL

    scale = GenX.ModelScalingFactor   # ParameterScale = 1
    @test inputs["ASYMMETRIC_LINES"] == [1]
    @test inputs["pTrans_Reverse_Offset"] ≈ [(500.0 - fwd_cap[1]) / scale, 0.0]
    @test inputs["pPercent_Loss_Reverse"] ≈ [fwd_loss[1], 0.05]
    @test inputs["pTrans_Max_Possible_Reverse"] ≈
          inputs["pTrans_Max_Possible"] .+ inputs["pTrans_Reverse_Offset"]

    T = inputs["T"]
    cap = value.(EP[:eAvail_Trans_Cap])
    cap_rev = value.(EP[:eAvail_Trans_Cap_Reverse])
    flow = value.(EP[:vFLOW])

    # Expansion is the same in both directions, so the offset is unchanged after expansion
    @test cap_rev .- cap ≈ inputs["pTrans_Reverse_Offset"]
    # Flows stay within the forward and reverse capacities
    for l in 1:inputs["L"], t in 1:T
        @test flow[l, t] <= cap[l] + 1e-6
        @test flow[l, t] >= -cap_rev[l] - 1e-6
    end
    # Losses use the forward percentage for positive flows and the reverse one for negative flows
    loss = value.(EP[:vTLOSS])
    pct, pct_rev = inputs["pPercent_Loss"], inputs["pPercent_Loss_Reverse"]
    for l in inputs["LOSS_LINES"], t in 1:T
        expected = pct[l] * max(flow[l, t], 0) + pct_rev[l] * max(-flow[l, t], 0)
        @test loss[l, t]≈expected atol=1e-5
    end
    # One expansion variable and one cost per line
    expansion = value.(EP[:vNEW_TRANS_CAP])
    @test value(EP[:eTotalCNetworkExp]) ≈
          sum(expansion[l] * inputs["pC_Line_Reinforcement"][l]
              for l in inputs["EXPANSION_LINES"])
    # Tighter limits and higher losses cannot make the system cheaper
    tol = get_attribute(EP, "ipm_optimality_tolerance") * objective_value(EP)
    @test objective_value(EP) >= THREE_ZONES_OBJ - tol
end

@testset "Quadratic losses with asymmetric capacity" begin
    case = copy_case(THREE_ZONES)
    set_line_column!(case, "Line_Max_Flow_Reverse_MW", [500.0, 3000.0])
    set_line_column!(case, "Line_Voltage_kV", [345.0, 345.0])
    set_line_column!(case, "Line_Resistance_Ohms", [10.0, 10.0])
    # Only used for percentage losses; ignored (with a warning) for quadratic losses
    set_line_column!(case, "Line_Loss_Percentage_Reverse", [0.05, 0.05])
    setup = merge(copy(THREE_ZONES_SETUP), Dict("Trans_Loss_Segments" => 2))
    settings = settings_with(setup)

    @test_logs (:warn, r"only used when Trans_Loss_Segments = 1") match_mode=:any quiet() do
        GenX.load_inputs(settings, case)
    end

    EP, inputs, _ = quiet(() -> run_genx_case_testing(case, setup))
    @test termination_status(EP) == JuMP.MOI.OPTIMAL
    # Segments for negative flows span the maximum possible reverse flow
    S = inputs["TRANS_LOSS_SEGS"]
    for l in inputs["LOSS_LINES"]
        @test normalized_rhs(EP[:cTAuxMaxPos][l, 1, 1]) ≈ inputs["pTrans_Max_Possible"][l] / S
        @test normalized_rhs(EP[:cTAuxMaxNeg][l, 1, 1]) ≈
              inputs["pTrans_Max_Possible_Reverse"][l] / S
    end
    flow = value.(EP[:vFLOW])
    cap_rev = value.(EP[:eAvail_Trans_Cap_Reverse])
    @test all(flow[l, t] >= -cap_rev[l] - 1e-6 for l in 1:inputs["L"], t in 1:inputs["T"])
end

@testset "Unit commitment phantom-loss constraints" begin
    # With UCommit = 1 a single binary chooses the flow direction. The reverse-capacity term is
    # linearized as vPROD_TRANSCAP_ON + offset * binary, so only asymmetric lines carry the offset.
    case = copy_case(THREE_ZONES)
    set_line_column!(case, "Line_Max_Flow_Reverse_MW", [500.0, missing])
    settings = settings_with(merge(copy(THREE_ZONES_SETUP), Dict("UCommit" => 1)))
    EP = quiet() do
        inputs = GenX.load_inputs(settings, case)
        GenX.generate_model(settings, inputs, configure_solver(case, HiGHS.Optimizer))
    end
    offset = (500.0 - 2950.0) / GenX.ModelScalingFactor
    @test normalized_coefficient(EP[:cTAuxNegUB][1, 1], EP[:vTAUX_POS_ON][1, 1]) ≈ offset
    @test normalized_coefficient(EP[:cTAuxNegUB][2, 1], EP[:vTAUX_POS_ON][2, 1]) == 0
end

@testset "DC-OPF with reverse capacity and discrete builds" begin
    case = copy_case(DCOPF_EXPANSION)
    n_lines = length(network_line_column(case, "Line_Max_Flow_MW"))
    reverse = Vector{Any}(missing, n_lines)
    reverse[1] = 80.0   # fixed line
    reverse[2] = 70.0   # discrete-build corridor with existing capacity of 100 MW
    set_line_column!(case, "Line_Max_Flow_Reverse_MW", reverse)
    setup = Dict("DC_OPF" => 1,
        "NetworkExpansion" => 1,
        "DiscreteInvestments" => 1,
        "Trans_Loss_Segments" => 0,
        "StorageLosses" => 0)
    settings = settings_with(setup)

    inputs = @test_logs (:warn, r"DC_OPF = 1 and lines") match_mode=:any quiet() do
        GenX.load_inputs(settings, case)
    end

    scale = settings["ParameterScale"] == 1 ? GenX.ModelScalingFactor : 1
    offset = inputs["pTrans_Reverse_Offset"]
    line_map = inputs["LINE_MAP_ORIGINAL"]
    DISCRETE = inputs["DISCRETE_BUILD_LINES"]
    corridor2 = [l for l in 1:inputs["L"] if line_map[l] == 2]
    new_lines = intersect(corridor2, DISCRETE)
    residual = setdiff(corridor2, DISCRETE)
    @test !isempty(new_lines)
    @test length(residual) == 1
    # New discrete lines are new circuits, so they do not inherit the corridor's reverse offset
    @test all(iszero, offset[new_lines])
    # The existing line keeps its own offset
    @test offset[only(residual)] ≈ (70.0 - 100.0) / scale
    @test offset[only(l for l in 1:inputs["L"] if line_map[l] == 1)] ≈ (80.0 - 100.0) / scale

    EP, inputs, _ = quiet(() -> run_genx_case_testing(case, setup))
    @test termination_status(EP) == JuMP.MOI.OPTIMAL
    flow = value.(EP[:vFLOW])
    cap = value.(EP[:eAvail_Trans_Cap])
    cap_rev = value.(EP[:eAvail_Trans_Cap_Reverse])
    for l in 1:inputs["L"], t in 1:inputs["T"]
        @test flow[l, t] <= cap[l] + 1e-6
        @test flow[l, t] >= -cap_rev[l] - 1e-6
    end
end

# ------------------------------------------------------------------------------------------------
# Multi-stage
#
# Two zones and one line, defined from zone 2 to zone 1, so power from the cheap generator in zone 1
# to the demand in zone 2 flows in the line's reverse direction. The reverse capacity (50 MW) is
# below the forward capacity (150 MW). Building transmission is far cheaper than running the
# expensive generator in zone 2, so the model builds exactly enough to serve zone 2's demand of
# 100 MW and then 150 MW. Each build adds the same capacity to both directions.
# ------------------------------------------------------------------------------------------------

const MS_DEMAND_Z2 = [100.0, 150.0]
const MS_FWD = 150.0
const MS_REV = 50.0

function write_multistage_case(dir::AbstractString; reverse_by_stage = [MS_REV, MS_REV])
    cp(joinpath(MS_ANALYTICAL, "highs_settings.yml"), joinpath(dir, "highs_settings.yml"))
    thermal_header = "Resource,Zone,Model,New_Build,Can_Retire,Existing_Cap_MW,Max_Cap_MW," *
                     "Min_Cap_MW,Inv_Cost_per_MWyr,Fixed_OM_Cost_per_MWyr,Var_OM_Cost_per_MWh," *
                     "Heat_Rate_MMBTU_per_MWh,Fuel,Cap_Size,Start_Cost_per_MW," *
                     "Start_Fuel_MMBTU_per_MW,Up_Time,Down_Time,Ramp_Up_Percentage," *
                     "Ramp_Dn_Percentage,Min_Power,Reg_Max,Rsv_Max,Reg_Cost,Rsv_Cost,region,cluster"
    for (p, demand) in enumerate(MS_DEMAND_Z2)
        stage = joinpath(dir, "inputs_p$p")
        mkpath(joinpath(stage, "resources"))
        mkpath(joinpath(stage, "system"))
        write(joinpath(stage, "resources", "Thermal.csv"),
            """
            $thermal_header
            cheap,1,1,0,0,1000,-1,0,0,0,1.0,0.0,None,1,0,0,0,0,1.0,1.0,0.0,0,0,0,0,R,1
            expensive,2,1,0,0,1000,-1,0,0,0,100.0,0.0,None,1,0,0,0,0,1.0,1.0,0.0,0,0,0,0,R,1
            """)
        write(joinpath(stage, "resources", "Resource_multistage_data.csv"),
            """
            Resource,Capital_Recovery_Period,Lifetime,Min_Retired_Cap_MW,Min_Retired_Energy_Cap_MW,Min_Retired_Charge_Cap_MW
            cheap,20,50,0,0,0
            expensive,20,50,0,0,0
            """)
        write(joinpath(stage, "system", "Demand_data.csv"),
            """
            Voll,Demand_Segment,Cost_of_Demand_Curtailment_per_MW,Max_Demand_Curtailment,Rep_Periods,Timesteps_per_Rep_Period,Sub_Weights,Time_Index,Demand_MW_z1,Demand_MW_z2
            50000,1,1,1,1,4,8760.0,1,0.0,$demand
            ,,,,,,,2,0.0,$demand
            ,,,,,,,3,0.0,$demand
            ,,,,,,,4,0.0,$demand
            """)
        write(joinpath(stage, "system", "Fuels_data.csv"),
            """
            Time_Index,None
            0,0.0
            1,0.0
            2,0.0
            3,0.0
            4,0.0
            """)
        write(joinpath(stage, "system", "Generators_variability.csv"),
            """
            Time_Index,cheap,expensive
            1,1.0,1.0
            2,1.0,1.0
            3,1.0,1.0
            4,1.0,1.0
            """)
        write(joinpath(stage, "system", "Network.csv"),
            """
            ,Network_zones,Network_Lines,Start_Zone,End_Zone,Line_Max_Flow_MW,Line_Max_Flow_Reverse_MW,Line_Max_Reinforcement_MW,Line_Reinforcement_Cost_per_MWyr,Line_Max_Flow_Possible_MW,Capital_Recovery_Period
            A,z1,1,2,1,$MS_FWD,$(reverse_by_stage[p]),500,1000,1000,20
            B,z2,,,,,,,,,
            """)
    end
    return dir
end

function run_multistage_case(myopic::Int)
    case = write_multistage_case(mktempdir())
    ms = Dict("NumStages" => 2, "StageLengths" => [5, 5], "DiscountRate" => 0.05,
        "ConvergenceTolerance" => 1e-6, "Myopic" => myopic,
        "WriteIntermittentOutputs" => 0)
    setup = Dict("MultiStage" => 1, "MultiStageSettingsDict" => ms,
        "NetworkExpansion" => 1, "Trans_Loss_Segments" => 0,
        "ParameterScale" => 0, "UCommit" => 0, "OperationalReserves" => 0,
        "CO2Cap" => 0, "StorageLosses" => 0)
    EP, inputs, _ = quiet() do
        with_logger(ConsoleLogger(stderr, Logging.Error)) do
            run_genx_case_testing(case, setup)
        end
    end
    return EP, inputs
end

@testset "Multi-stage reverse capacity (myopic = $myopic)" for myopic in (0, 1)
    EP, inputs = run_multistage_case(myopic)
    built = 0.0
    for p in 1:2
        @test inputs[p]["pTrans_Reverse_Offset"] ≈ [MS_REV - MS_FWD]
        # Reverse capacity is just enough for zone 2's demand in each stage
        @test value(EP[p][:eAvail_Trans_Cap_Reverse][1])≈MS_DEMAND_Z2[p] rtol=1e-6
        # The same capacity was added in the forward direction
        built += value(EP[p][:vNEW_TRANS_CAP][1])
        @test value(EP[p][:eAvail_Trans_Cap][1])≈MS_FWD + built rtol=1e-6
        @test all(value.(EP[p][:vFLOW][1, :]) .≈ -MS_DEMAND_Z2[p])
    end
    @test built≈MS_DEMAND_Z2[end] - MS_REV rtol=1e-6
end

@testset "Multi-stage reverse offset must not change between stages" begin
    stage_inputs(offsets...) = Dict(p => Dict("pTrans_Reverse_Offset" => o)
    for (p, o) in enumerate(offsets))
    @test isnothing(GenX.validate_trans_reverse_offset_multistage(
        stage_inputs([0.0, -100.0], [0.0, -100.0]), 2))
    @test_throws ErrorException GenX.validate_trans_reverse_offset_multistage(
        stage_inputs([0.0, -100.0], [0.0, -50.0]), 2)
    # Inputs without transmission are not checked
    @test isnothing(GenX.validate_trans_reverse_offset_multistage(
        Dict(1 => Dict(), 2 => Dict()), 2))
end

end # module
