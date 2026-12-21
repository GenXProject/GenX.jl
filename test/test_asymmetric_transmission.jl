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
using YAML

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
    # Which lines the user gave a value for
    @test GenX.given_line_values(df, :Line_Max_Flow_Reverse_MW) == [true, false]
    @test GenX.given_line_values(df, :Line_Loss_Percentage_Reverse) == [false, false]
end

@testset "Validation names the column with the bad value" begin
    # Forward values stand in for blank reverse cells but are not validated as reverse values: a
    # file that loaded before (here a loss given as 5 rather than 0.05) still loads.
    case = copy_case(THREE_ZONES)
    loss = network_line_column(case, "Line_Loss_Percentage")
    set_line_column!(case, "Line_Loss_Percentage", [5.0, loss[2]])
    set_line_column!(case, "Line_Loss_Percentage_Reverse", [missing, 0.05])
    settings = settings_with(THREE_ZONES_SETUP)
    # The forward value is flagged under its own name, as a warning so that the file still loads
    inputs = @test_logs (:warn, r"Line_Loss_Percentage is outside \[0, 1\) for lines \[1\]") match_mode=:any quiet() do
        GenX.load_inputs(settings, case)
    end
    @test inputs["pPercent_Loss_Reverse"] ≈ [5.0, 0.05]
    # A reverse value the user did give is checked
    set_line_column!(case, "Line_Loss_Percentage_Reverse", [missing, 5.0])
    @test_throws r"Line_Loss_Percentage_Reverse.*lines \[2\]" quiet(() -> GenX.load_inputs(
        settings, case))
    set_line_column!(case, "Line_Loss_Percentage_Reverse", [missing, missing])
    # Likewise a negative forward capacity is a warning that names Line_Max_Flow_MW
    fwd = network_line_column(case, "Line_Max_Flow_MW")
    set_line_column!(case, "Line_Max_Flow_MW", [fwd[1], -1.0])
    @test_logs (:warn, r"Line_Max_Flow_MW is negative for lines \[2\]") match_mode=:any quiet() do
        GenX.load_inputs(settings, case)
    end
    set_line_column!(case, "Line_Max_Flow_MW", fwd)
    set_line_column!(case, "Line_Max_Flow_Reverse_MW", [-1.0, missing])
    @test_throws r"Line_Max_Flow_Reverse_MW.*lines \[1\]" quiet(() -> GenX.load_inputs(
        settings, case))
end

@testset "Warning for expandable one-way lines" begin
    case = copy_case(THREE_ZONES)
    set_line_column!(case, "Line_Max_Flow_Reverse_MW", [0.0, missing])
    settings = settings_with(THREE_ZONES_SETUP)
    @test_logs (:warn, r"lines \[1\] have capacity in only one direction") match_mode=:any quiet() do
        GenX.load_inputs(settings, case)
    end
    # No warning when the line cannot be expanded
    set_line_column!(case, "Line_Max_Stage_Reinforcement_MW", [-1.0, 2000.0])
    @test_logs min_level=Logging.Warn quiet(() -> GenX.load_inputs(settings, case))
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
        # Loss coefficients: segment s of each direction has slope (2s - 1) times its own width
        for s in 1:S
            pos = normalized_coefficient(EP[:cTLoss][l, 1], EP[:vTAUX_POS][l, s, 1])
            neg = normalized_coefficient(EP[:cTLoss][l, 1], EP[:vTAUX_NEG][l, s, 1])
            @test pos ≈ -inputs["pTrans_Loss_Coef"][l] * (2s - 1) *
                        inputs["pTrans_Max_Possible"][l] / S
            @test neg ≈ -inputs["pTrans_Loss_Coef"][l] * (2s - 1) *
                        inputs["pTrans_Max_Possible_Reverse"][l] / S
        end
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

@testset "Discrete-build corridor with only reverse capacity keeps it" begin
    case = copy_case(DCOPF_EXPANSION)
    n_lines = length(network_line_column(case, "Line_Max_Flow_MW"))
    fwd = Vector{Any}(network_line_column(case, "Line_Max_Flow_MW"))
    reverse = Vector{Any}(missing, n_lines)
    fwd[2] = 0.0        # discrete-build corridor
    reverse[2] = 500.0  # with existing capacity only in the reverse direction
    set_line_column!(case, "Line_Max_Flow_MW", fwd)
    set_line_column!(case, "Line_Max_Flow_Reverse_MW", reverse)
    settings = settings_with(Dict("DC_OPF" => 1, "NetworkExpansion" => 1,
        "DiscreteInvestments" => 1, "Trans_Loss_Segments" => 0, "StorageLosses" => 0))
    inputs = @test_logs (:warn, r"capacity in only one direction") match_mode=:any quiet() do
        GenX.load_inputs(settings, case)
    end
    scale = settings["ParameterScale"] == 1 ? GenX.ModelScalingFactor : 1
    corridor2 = [l for l in 1:inputs["L"] if inputs["LINE_MAP_ORIGINAL"][l] == 2]
    residual = setdiff(corridor2, inputs["DISCRETE_BUILD_LINES"])
    # The existing row is kept, with 0 forward and 500 MW reverse capacity
    @test length(residual) == 1
    @test inputs["pTrans_Max"][only(residual)] == 0
    @test inputs["pTrans_Reverse_Offset"][only(residual)] ≈ 500.0 / scale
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

"""
Write the inputs of one stage of the two-zone case to `stage`. `network` gives the columns of the
single line, in order.
"""
function write_two_zone_inputs(stage::AbstractString; demand::Real,
    network::Vector{<:Pair})
    thermal_header = "Resource,Zone,Model,New_Build,Can_Retire,Existing_Cap_MW,Max_Cap_MW," *
                     "Min_Cap_MW,Inv_Cost_per_MWyr,Fixed_OM_Cost_per_MWyr,Var_OM_Cost_per_MWh," *
                     "Heat_Rate_MMBTU_per_MWh,Fuel,Cap_Size,Start_Cost_per_MW," *
                     "Start_Fuel_MMBTU_per_MW,Up_Time,Down_Time,Ramp_Up_Percentage," *
                     "Ramp_Dn_Percentage,Min_Power,Reg_Max,Rsv_Max,Reg_Cost,Rsv_Cost,region,cluster"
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
    # The line runs from zone 2 to zone 1, so power for zone 2 flows in its reverse direction
    cols = ["Network_zones" => "z1", "Network_Lines" => 1, "Start_Zone" => 2, "End_Zone" => 1]
    append!(cols, network)
    write(joinpath(stage, "system", "Network.csv"),
        "," * join(first.(cols), ",") * "\n" *
        "A," * join(last.(cols), ",") * "\n" *
        "B,z2" * ","^(length(cols) - 1) * "\n")
    return stage
end

function write_multistage_case(dir::AbstractString; reverse_by_stage = [MS_REV, MS_REV],
    possible_by_stage = [1000, 1000], extra_network::Vector{<:Pair} = Pair[])
    cp(joinpath(MS_ANALYTICAL, "highs_settings.yml"), joinpath(dir, "highs_settings.yml"))
    for (p, demand) in enumerate(MS_DEMAND_Z2)
        write_two_zone_inputs(joinpath(dir, "inputs_p$p"); demand,
            network = vcat(["Line_Max_Flow_MW" => MS_FWD,
                    "Line_Max_Flow_Reverse_MW" => reverse_by_stage[p],
                    "Line_Max_Stage_Reinforcement_MW" => 500,
                    "Line_Reinforcement_Cost_per_MWyr" => 1000,
                    "Line_Max_Flow_Possible_MW" => possible_by_stage[p],
                    "Capital_Recovery_Period" => 20], extra_network))
    end
    return dir
end

function run_multistage_case(myopic::Int; segs::Int = 0, kwargs...)
    case = write_multistage_case(mktempdir(); kwargs...)
    ms = Dict("NumStages" => 2, "StageLengths" => [5, 5], "DiscountRate" => 0.05,
        "ConvergenceTolerance" => 1e-6, "Myopic" => myopic,
        "WriteIntermittentOutputs" => 0)
    setup = Dict("MultiStage" => 1, "MultiStageSettingsDict" => ms,
        "NetworkExpansion" => 1, "Trans_Loss_Segments" => segs,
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
        # Line_Max_Flow_Possible_MW (1000) is the forward maximum; the reverse one keeps the offset
        @test inputs[p]["pTrans_Max_Possible_Reverse"] ≈ [1000 + MS_REV - MS_FWD]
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

    # Capacity is only carried between stages with NetworkExpansion = 1. Without it, each stage
    # uses its own Network.csv, so lines can be added or changed between stages.
    ms_setup(ne) = Dict("NetworkExpansion" => ne, "Trans_Loss_Segments" => 1,
        "MultiStageSettingsDict" => Dict("NumStages" => 2))
    added_line = stage_inputs([0.0], [0.0, 0.0])
    @test isnothing(GenX.validate_transmission_multistage(ms_setup(0), added_line))
    @test_throws r"1 lines in stage 1 but 2 lines in stage 2" GenX.validate_transmission_multistage(
        ms_setup(1), added_line)
    @test isnothing(GenX.validate_transmission_multistage(ms_setup(0),
        stage_inputs([-100.0], [-50.0])))
end

@testset "Multi-stage runs reject a changed reverse offset (myopic = $myopic)" for myopic in (0, 1)
    @test_throws r"must be the same in every stage" run_multistage_case(myopic;
        reverse_by_stage = [MS_REV, 120.0])
end

@testset "Every multi-stage solver checks the transmission inputs" begin
    # Each solver that links stages runs the check before anything else, so inputs with a changed
    # offset and nothing else are enough to see it.
    inputs_d = Dict(1 => Dict("pTrans_Reverse_Offset" => [-100.0]),
        2 => Dict("pTrans_Reverse_Offset" => [-50.0]))
    setup(myopic) = Dict("NetworkExpansion" => 1, "Trans_Loss_Segments" => 0,
        "MultiStageSettingsDict" => Dict("NumStages" => 2, "Myopic" => myopic,
            "ConvergenceTolerance" => 0.01, "WriteIntermittentOutputs" => 0))
    msg = r"must be the same in every stage"
    @test_throws msg GenX.run_ddp(mktempdir(), Dict(), setup(0), inputs_d)
    @test_throws msg GenX.run_myopic_multistage(mktempdir(), Dict(), setup(1), inputs_d)
    @test_throws msg GenX.run_myopic_multistage_benders(mktempdir(), inputs_d, setup(1),
        HiGHS.Optimizer)
    @test_throws msg GenX.link_stages!(Any[], setup(0), inputs_d)
end

@testset "Multi-stage maximum possible flow must cover capacity for loss bounds" begin
    quadratic = ["Line_Voltage_kV" => 345.0, "Line_Resistance_Ohms" => 10.0]
    msg = r"Line_Max_Flow_Possible_MW is below"
    # Below the line's existing forward capacity (150 MW)
    @test_throws msg run_multistage_case(0; segs = 2, possible_by_stage = [120, 1000],
        extra_network = quadratic)
    # Below the previous stage's maximum, which capacity built in stage 1 can reach
    @test_throws msg run_multistage_case(1; segs = 2, possible_by_stage = [1000, 500],
        extra_network = quadratic)
    # Not checked when the maximum is not used as a loss bound
    EP, _ = run_multistage_case(1; segs = 0, possible_by_stage = [1000, 500])
    @test all(termination_status(EP[p]) == JuMP.MOI.OPTIMAL for p in 1:2)
    # A valid maximum solves, and builds the same as without losses
    EP, inputs = run_multistage_case(1; segs = 2, extra_network = quadratic)
    @test all(termination_status(EP[p]) == JuMP.MOI.OPTIMAL for p in 1:2)
    @test value(EP[2][:eAvail_Trans_Cap_Reverse][1]) >= MS_DEMAND_Z2[2] - 1e-6
end

@testset "Maximum possible flow is checked against stage 1 capacity" begin
    setup = Dict("Trans_Loss_Segments" => 2, "UCommit" => 0, "ParameterScale" => 0)
    stages(fwd, possible) = Dict(p => Dict("pTrans_Max" => [fwd[p]],
        "pTrans_Max_Possible" => [possible[p]], "LOSS_LINES" => [1])
    for p in eachindex(fwd))
    check(fwd, possible) = GenX.validate_trans_max_possible_multistage(setup,
        stages(fwd, possible), length(fwd))
    # A later stage's Line_Max_Flow_MW is replaced by the capacity carried over, so a stale value
    # above that stage's maximum is not an error
    @test isnothing(check([150.0, 900.0], [800.0, 800.0]))
    @test isnothing(check([150.0, 150.0], [150.0, 400.0]))
    @test_throws r"stage 1, .*120.0 < Line_Max_Flow_MW 150.0" check([150.0, 150.0],
        [120.0, 1000.0])
    @test_throws r"stage 2, .*500.0 < previous stage's" check([150.0, 150.0], [1000.0, 500.0])
    # Lines without losses are not checked
    no_loss = stages([150.0], [100.0])
    no_loss[1]["LOSS_LINES"] = Int[]
    @test isnothing(GenX.validate_trans_max_possible_multistage(setup, no_loss, 1))
end

# ------------------------------------------------------------------------------------------------
# Single stage, two zones: reverse capacity above forward, with linear losses
# ------------------------------------------------------------------------------------------------

@testset "Reverse capacity above forward with linear losses" begin
    case = mktempdir()
    cp(joinpath(MS_ANALYTICAL, "highs_settings.yml"), joinpath(case, "highs_settings.yml"))
    # Forward 50 MW, reverse 150 MW; zone 2 needs 120 MW, which can only come in reverse
    write_two_zone_inputs(case; demand = 120.0,
        network = ["Line_Max_Flow_MW" => 50.0, "Line_Max_Flow_Reverse_MW" => 150.0,
            "Line_Loss_Percentage" => 0.01, "Line_Loss_Percentage_Reverse" => 0.02])
    setup = Dict("NetworkExpansion" => 0, "Trans_Loss_Segments" => 1, "ParameterScale" => 0,
        "UCommit" => 0, "OperationalReserves" => 0, "CO2Cap" => 0, "StorageLosses" => 0)
    EP, inputs, _ = quiet(() -> run_genx_case_testing(case, setup))
    @test termination_status(EP) == JuMP.MOI.OPTIMAL
    flow = value.(EP[:vFLOW][1, :])
    # The reverse flow exceeds the forward capacity (the auxiliary flows are bounded by the
    # larger capacity) and stays within the reverse capacity
    @test all(flow .<= -120.0 + 1e-6)
    @test all(flow .>= -150.0 - 1e-6)
    # The expensive generator in zone 2 is not needed
    @test sum(value.(EP[:vP][2, :])) ≈ 0 atol = 1e-6
    # Losses use the reverse percentage
    @test value.(EP[:vTLOSS][1, :]) ≈ 0.02 .* abs.(flow)
end

@testset "Unit commitment with reverse capacity above forward solves (losses: $segs)" for segs in (1, 2)
    # With UCommit = 1 a binary picks the flow direction and the reverse bound carries the offset
    # term. The same two-zone case as above, small enough to solve as a MILP.
    case = mktempdir()
    cp(joinpath(MS_ANALYTICAL, "highs_settings.yml"), joinpath(case, "highs_settings.yml"))
    write_two_zone_inputs(case; demand = 120.0,
        network = ["Line_Max_Flow_MW" => 50.0, "Line_Max_Flow_Reverse_MW" => 150.0,
            "Line_Loss_Percentage" => 0.01, "Line_Loss_Percentage_Reverse" => 0.02,
            "Line_Voltage_kV" => 345.0, "Line_Resistance_Ohms" => 10.0])
    setup = Dict("NetworkExpansion" => 0, "Trans_Loss_Segments" => segs, "ParameterScale" => 0,
        "UCommit" => 1, "OperationalReserves" => 0, "CO2Cap" => 0, "StorageLosses" => 0)
    EP, inputs, _ = quiet() do
        with_logger(ConsoleLogger(stderr, Logging.Error)) do
            run_genx_case_testing(case, setup)
        end
    end
    @test termination_status(EP) == JuMP.MOI.OPTIMAL
    flow = value.(EP[:vFLOW][1, :])
    @test all(flow .<= -120.0 + 1e-6)
    @test all(flow .>= -150.0 - 1e-6)
    @test sum(value.(EP[:vP][2, :])) ≈ 0 atol = 1e-6
end

# ------------------------------------------------------------------------------------------------
# Benders and monolithic agree with a binding reverse limit and a different reverse loss
# ------------------------------------------------------------------------------------------------

const BENDERS_CASE = joinpath(@__DIR__, "benders", "1_three_zones")

"Settings and inputs of the case in `case_dir`, with `Benders` set to `benders`."
function load_benders_case(case_dir::AbstractString, benders::Int)
    settings_path = joinpath(case_dir, "settings")
    genx_settings = joinpath(settings_path, "genx_settings.yml")
    YAML.write_file(genx_settings,
        merge(YAML.load_file(genx_settings), Dict("Benders" => benders)))
    setup = quiet(() -> configure_settings(genx_settings,
        joinpath(settings_path, "output_settings.yml")))
    merge!(setup, GenX.configure_benders(joinpath(settings_path, "benders_settings.yml")))
    setup["settings_path"] = settings_path
    inputs = quiet(() -> load_inputs(setup, case_dir))
    return setup, inputs
end

@testset "Benders matches monolithic with asymmetric transmission" begin
    case = copy_case(BENDERS_CASE)
    for d in ("results", "results_benders")
        rm(joinpath(case, d); recursive = true, force = true)
    end
    # HiGHS sets up its thread scheduler on the first solve in a process, and a later solve that
    # asks for a different number of threads fails (OTHER_ERROR). Earlier tests solve with the
    # default, so reset the scheduler, then solve on one thread, as the Benders settings do.
    HiGHS.Highs_resetGlobalScheduler(1)
    highs = joinpath(case, "settings", "highs_settings.yml")
    YAML.write_file(highs, merge(YAML.load_file(highs), Dict("Method" => "simplex", "threads" => 1)))
    set_line_column!(case, "Line_Max_Flow_Reverse_MW", [1500.0, missing])
    set_line_column!(case, "Line_Loss_Percentage_Reverse", [missing, 0.05])

    setup, inputs = load_benders_case(case, 0)
    EP = quiet(() -> GenX.generate_model(setup, inputs,
        GenX.configure_solver(setup["settings_path"], HiGHS.Optimizer; solver_name = "highs")))
    @objective(EP, Min, setup["ObjScale"] * EP[:eObj])
    set_silent(EP)
    optimize!(EP)
    @test termination_status(EP) == MOI.OPTIMAL
    optimum = objective_value(EP)
    # The reverse limit of line 1 binds in the monolithic solution
    @test minimum(value.(EP[:vFLOW][1, :])) ≈ -value(EP[:eAvail_Trans_Cap_Reverse][1]) rtol = 1e-6

    setup, inputs = load_benders_case(case, 1)
    benders_inputs = quiet(() -> GenX.generate_benders_inputs(setup, inputs,
        GenX.separate_inputs_subperiods(inputs), HiGHS.Optimizer))
    results = with_logger(ConsoleLogger(stderr, Logging.Error)) do
        quiet(() -> GenX.MacroEnergySolvers.benders(benders_inputs["planning_problem"],
            benders_inputs["subproblems"], benders_inputs["planning_variables_sub"], setup))
    end
    lb, ub = results.LB_hist[end], results.UB_hist[end]
    @test lb <= optimum * (1 + 1e-6)
    @test optimum <= ub * (1 + 1e-6)
    @test abs(ub - optimum) / abs(optimum) <= 1e-3
end

end # module
