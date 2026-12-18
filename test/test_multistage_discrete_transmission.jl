module TestMultiStageDiscreteTransmission

using Test
using GenX
using CSV, DataFrames
using YAML

include(joinpath(@__DIR__, "utilities.jl"))

# Discrete transmission builds (DiscreteInvestments = 1, Discrete_Build = 1) in multi-stage runs,
# on the DC-OPF expansion case (test/DCOPF_expansion) laid out as two stages. Stage 2 has more
# demand, so that it wants more transmission than the corridors allow in total.

const SRC = joinpath(@__DIR__, "DCOPF_expansion")
const DISCRETE_CORRIDORS = [2, 4, 7, 8]   # Lines of Network.csv with Discrete_Build = 1
const LINE_SIZE = 100.0                   # Their New_Line_Cap_Size_MW
const STAGE_DEMAND_FACTOR = [1.0, 1.6]

# Total capacity a discrete corridor may reach: two candidate lines above its existing capacity. One
# of them may be built in each stage, at most (Line_Max_Stage_Reinforcement_MW = LINE_SIZE).
max_possible(existing) = existing + 2 * LINE_SIZE

"""
Lay out the DC-OPF expansion case as a two-stage case in `dst`, with the same network in both
stages. Returns `dst`.
"""
function make_case(dst::AbstractString; benders::Int, myopic::Int)
    settings_path = joinpath(dst, "settings")
    mkpath(settings_path)
    for f in ("highs_settings.yml", "highs_benders_planning_settings.yml",
        "highs_benders_subprob_settings.yml", "benders_settings.yml")
        cp(joinpath(SRC, "settings", f), joinpath(settings_path, f))
    end
    # A multi-stage Benders run takes none of the LP hot-starts of the single-stage case.
    YAML.write_file(joinpath(settings_path, "benders_settings.yml"),
        Dict("ConvTol" => 1.0e-4, "MaxIter" => 300, "MaxCpuTime" => 7200,
            "StabParam" => 0.0, "StabDynamic" => false, "ExpectFeasibleSubproblems" => false))
    genx_settings = YAML.load_file(joinpath(SRC, "settings", "genx_settings.yml"))
    merge!(genx_settings, Dict("MultiStage" => 1, "Benders" => benders))
    YAML.write_file(joinpath(settings_path, "genx_settings.yml"), genx_settings)
    YAML.write_file(joinpath(settings_path, "multi_stage_settings.yml"),
        Dict("NumStages" => 2, "StageLengths" => [10, 10], "DiscountRate" => 0.045,
            "ConvergenceTolerance" => 0.01, "Myopic" => myopic,
            "WriteIntermittentOutputs" => 0))

    for t in 1:2
        stage = joinpath(dst, "inputs", "inputs_p$t")
        mkpath(stage)
        cp(joinpath(SRC, "resources"), joinpath(stage, "resources"))
        cp(joinpath(SRC, "system"), joinpath(stage, "system"))

        # No retirements: a myopic first stage would retire the capacity it does not need, and
        # leave the second stage short of generation rather than of transmission. No minimum
        # output either: zone 3's generator reaches the network only through corridor 4, which has
        # no existing line, so with a minimum output a plan that builds nothing would be
        # infeasible.
        thermal_csv = joinpath(stage, "resources", "Thermal.csv")
        thermal = CSV.read(thermal_csv, DataFrame)
        thermal[!, :Can_Retire] .= 0
        thermal[!, :Min_Power] .= 0.0
        CSV.write(thermal_csv, thermal)
        CSV.write(joinpath(stage, "resources", "Resource_multistage_data.csv"),
            DataFrame(Resource = thermal.Resource, WACC = 0.045, Capital_Recovery_Period = 20,
                Lifetime = 30, Min_Retired_Cap_MW = 0.0, Min_Retired_Energy_Cap_MW = 0.0,
                Min_Retired_Charge_Cap_MW = 0.0))

        demand_csv = joinpath(stage, "system", "Demand_data.csv")
        demand = CSV.read(demand_csv, DataFrame)
        for c in filter(startswith("Demand_MW_z"), names(demand))
            demand[!, c] = demand[!, c] .* STAGE_DEMAND_FACTOR[t]
        end
        CSV.write(demand_csv, demand)

        network_csv = joinpath(stage, "system", "Network.csv")
        network = CSV.read(network_csv, DataFrame)
        is_line = .!ismissing.(network.Network_Lines)
        discrete = is_line .& (coalesce.(network.Discrete_Build, 0) .== 1)
        network[discrete, :Line_Max_Stage_Reinforcement_MW] .= LINE_SIZE
        network[!, :Line_Max_Flow_Possible_MW] = [is_line[i] ?
                                                  (discrete[i] ?
                                                   max_possible(network.Line_Max_Flow_MW[i]) :
                                                   network.Line_Max_Flow_MW[i] +
                                                   network.Line_Max_Stage_Reinforcement_MW[i]) :
                                                  missing for i in 1:nrow(network)]
        network[!, :Capital_Recovery_Period] = [is_line[i] ? 30 : missing
                                                for i in 1:nrow(network)]
        CSV.write(network_csv, network)
    end
    return dst
end

"""Settings of the case in `dst`, as `run_genx_case!` reads them."""
function read_setup(dst::AbstractString)
    settings_path = joinpath(dst, "settings")
    setup = GenX.configure_settings(joinpath(settings_path, "genx_settings.yml"),
        joinpath(settings_path, "output_settings.yml"))
    setup["MultiStageSettingsDict"] = GenX.configure_settings_multistage(
        joinpath(settings_path, "multi_stage_settings.yml"))
    return setup
end

"""Load and configure the inputs of both stages."""
function load_stages(dst::AbstractString, setup::Dict)
    inputs = Dict()
    redirect_stdout(devnull) do
        for t in 1:2
            setup["MultiStageSettingsDict"]["CurStage"] = t
            inputs[t] = configure_multi_stage_inputs(
                load_inputs(setup, joinpath(dst, "inputs", "inputs_p$t")),
                setup["MultiStageSettingsDict"], setup["NetworkExpansion"])
            compute_cumulative_min_retirements!(inputs, t)
        end
    end
    return inputs
end

existing_capacity(inputs, c) = inputs["pTrans_Max"][first(GenX.corridor_lines(inputs)[c])]

@testset "Inputs of a multi-stage discrete corridor" begin
    mktempdir() do tmp
        case = make_case(joinpath(tmp, "case"); benders = 0, myopic = 1)
        setup = read_setup(case)
        inputs = load_stages(case, setup)
        @test GenX.validate_discrete_lines_multistage(inputs, 2) === nothing

        for t in 1:2
            inp = inputs[t]
            rows = GenX.corridor_lines(inp)
            DISCRETE = inp["DISCRETE_BUILD_LINES"]
            # Candidates get no continuous build variable.
            @test isempty(intersect(inp["EXPANSION_LINES"], DISCRETE))
            for c in DISCRETE_CORRIDORS
                # One candidate line per LINE_SIZE between the existing and the possible capacity,
                # for all stages together, not per stage.
                @test length(intersect(rows[c], DISCRETE)) == 2
                @test inp["pMax_Corridor_Stage_Reinforcement"][c] == LINE_SIZE
            end
        end

        # A stage whose split differs from stage 1 cannot be linked to it.
        network_csv = joinpath(case, "inputs", "inputs_p2", "system", "Network.csv")
        network = CSV.read(network_csv, DataFrame)
        network[DISCRETE_CORRIDORS[1], :Line_Max_Flow_Possible_MW] += LINE_SIZE
        CSV.write(network_csv, network)
        @test_throws r"discrete-build transmission lines of stage 2 differ" GenX.validate_discrete_lines_multistage(
            load_stages(case, setup), 2)
    end
end

"""
Check one stage of a solved multi-stage run: total corridor capacity, single builds, and the DC-OPF
coupling of every line in service. `avail(l)`, `built(l)` and `online(l)` are the stage's
`eAvail_Trans_Cap`, `vNEW_TRANS_LINES` and `eTransLineOnline` of line `l`.
"""
function check_stage(inputs, avail, built, online, existing_online)
    rows = GenX.corridor_lines(inputs)
    DISCRETE = inputs["DISCRETE_BUILD_LINES"]
    for c in DISCRETE_CORRIDORS
        total = sum(avail(l) for l in rows[c])
        @test total <= max_possible(existing_capacity(inputs, c)) + 1e-6
        # At most one LINE_SIZE line per corridor and stage.
        @test sum(built(l) for l in intersect(rows[c], DISCRETE)) <= 1 + 1e-6
    end
    for l in DISCRETE
        @test online(l) <= 1 + 1e-6
        # A line built before stays in service and is not built again.
        if existing_online(l) > 0.5
            @test online(l) > 0.5
            @test built(l) < 0.5
        end
    end
end

@testset "Myopic multi-stage run with discrete transmission builds" begin
    mktempdir() do tmp
        case = make_case(joinpath(tmp, "case"); benders = 0, myopic = 1)
        setup = merge(GenX.default_settings(), read_setup(case))
        inputs_path = joinpath(case, "inputs")
        cp(joinpath(case, "settings", "highs_settings.yml"),
            joinpath(inputs_path, "highs_settings.yml"))
        models, inputs, _ = redirect_stdout(devnull) do
            run_genx_case_testing(inputs_path, setup)
        end

        for t in 1:2
            EP = models[t]
            @test termination_status(EP) == MOI.OPTIMAL
            # No candidate line has a continuous build variable.
            @test isempty(intersect(axes(EP[:vNEW_TRANS_CAP], 1),
                inputs[t]["DISCRETE_BUILD_LINES"]))
        end

        EP1, EP2 = models[1], models[2]
        online1(l) = value(EP1[:eTransLineOnline][l])
        check_stage(inputs[1], l -> value(EP1[:eAvail_Trans_Cap][l]),
            l -> value(EP1[:vNEW_TRANS_LINES][l]), online1, l -> 0.0)
        check_stage(inputs[2], l -> value(EP2[:eAvail_Trans_Cap][l]),
            l -> value(EP2[:vNEW_TRANS_LINES][l]),
            l -> value(EP2[:eTransLineOnline][l]), online1)

        # Each stage builds one line on some corridor, and stage 2 builds a second line on a
        # corridor that stage 1 expanded, up to its total limit and no further.
        DISCRETE = inputs[1]["DISCRETE_BUILD_LINES"]
        @test sum(round.(Int, value.(EP1[:vNEW_TRANS_LINES]))) >= 1
        @test sum(round.(Int, value.(EP2[:vNEW_TRANS_LINES]))) >= 1
        rows = GenX.corridor_lines(inputs[2])
        totals = [sum(value(EP2[:eAvail_Trans_Cap][l]) for l in rows[c])
                  for c in DISCRETE_CORRIDORS]
        limits = [max_possible(existing_capacity(inputs[2], c)) for c in DISCRETE_CORRIDORS]
        @test any(isapprox.(totals, limits))

        # Under DC-OPF a line built in stage 1 carries its DC-OPF flow in stage 2.
        T, Z = inputs[2]["T"], inputs[2]["Z"]
        for l in DISCRETE
            online1(l) > 0.5 || continue
            angle = [sum(inputs[2]["pNet_Map"][l, z] * value(EP2[:vANGLE][z, t]) for z in 1:Z)
                     for t in 1:T]
            flow = value.(EP2[:vFLOW][l, :])
            @test maximum(abs.(flow .- inputs[2]["pDC_OPF_coeff"][l] .* angle)) <= 1e-4
        end

        # A MIP solver returns a built line's binary only to within its integrality tolerance. The
        # capacity carried into stage 2 is rounded to whole lines, so stage 2 solves the same with
        # stage-1 builds slightly off 1: slightly above made the DC-OPF constraints of the line
        # contradict each other, slightly below let the build order block the corridor's next line.
        size = LINE_SIZE / (setup["ParameterScale"] == 1 ? GenX.ModelScalingFactor : 1)
        @test GenX.carried_over_line_capacity(inputs[2], DISCRETE[1], size * (1 + 1e-9)) == size
        @test GenX.carried_over_line_capacity(inputs[2], DISCRETE[1], size * (1 - 1e-6)) == size
        @test GenX.carried_over_line_capacity(inputs[2], DISCRETE[1], 1e-7) == 0
        fixed_line = first(setdiff(1:inputs[2]["L"], DISCRETE))
        @test GenX.carried_over_line_capacity(inputs[2], fixed_line, 123.4567) == 123.4567
        obj2 = objective_value(EP2)
        built1 = [l for l in DISCRETE if online1(l) > 0.5]
        @test !isempty(built1)
        for δ in (1e-9, -1e-6)
            for l in built1
                set_normalized_rhs(EP2[:cExistingTransCap][l],
                    GenX.carried_over_line_capacity(inputs[2], l,
                        value(EP1[:eAvail_Trans_Cap][l]) * (1 + δ)))
            end
            redirect_stdout(devnull) do
                optimize!(EP2)
            end
            @test termination_status(EP2) == MOI.OPTIMAL
            @test objective_value(EP2) ≈ obj2 rtol=1e-6
        end
    end
end

# The perfect-foresight Benders problem is checked as built rather than solved: with the HiGHS
# version the tests pin (test/Project.toml), its planning MILP stops partway through the Benders
# iterations on this case. With newer HiGHS versions and with Gurobi it converges to the same plan
# as a monolithic myopic run.
@testset "Perfect-foresight multi-stage Benders with discrete transmission builds" begin
    mktempdir() do tmp
        case = make_case(joinpath(tmp, "case"); benders = 1, myopic = 0)
        setup = read_setup(case)
        merge!(setup, GenX.configure_benders(joinpath(case, "settings", "benders_settings.yml")))
        setup["settings_path"] = joinpath(case, "settings")
        settings_d = setup["MultiStageSettingsDict"]
        inputs = load_stages(case, setup)
        planning, planning_variables = redirect_stdout(devnull) do
            GenX.init_multistage_planning_problem(setup, inputs, HiGHS.Optimizer)
        end
        stages = planning.ext[:benders_stage_objects]
        var(t, n) = variable_by_name(planning, GenX.stage_name_prefix(t) * n)

        DISCRETE = inputs[1]["DISCRETE_BUILD_LINES"]
        rows = GenX.corridor_lines(inputs[1])
        for t in 1:2
            # Candidates have a binary build variable and no continuous one.
            @test isempty(intersect(axes(stages[t][:vNEW_TRANS_CAP], 1), DISCRETE))
            @test all(is_binary(stages[t][:vNEW_TRANS_LINES][l]) for l in DISCRETE)
            for c in DISCRETE_CORRIDORS
                # The corridor total over all of its lines is capped by Line_Max_Flow_Possible_MW.
                cap = constraint_object(stages[t][:cMaxFlowPossible][c])
                @test all(normalized_coefficient(stages[t][:cMaxFlowPossible][c],
                    var(t, "vTRANSMAX[$l]")) == 1 for l in rows[c])
                @test cap.set.upper == max_possible(existing_capacity(inputs[t], c))
                # One line per stage at most.
                @test normalized_rhs(stages[t][:cMaxStageDiscreteBuild][c]) == LINE_SIZE
            end
        end
        # Stage 2 starts from what stage 1 built: a candidate's existing capacity in stage 2 is
        # its stage-1 build times its size, and counts toward being in service.
        for l in DISCRETE
            link = stages[2][:cExistingTransCap][l]
            @test normalized_coefficient(link, var(1, "vNEW_TRANS_LINES[$l]")) == -LINE_SIZE
            @test normalized_coefficient(link, var(2, "vTRANSMAX[$l]")) == 1
            online = stages[2][:eTransLineOnline][l]
            @test coefficient(online, var(2, "vTRANSMAX[$l]")) == 1 / LINE_SIZE
            @test coefficient(online, var(2, "vNEW_TRANS_LINES[$l]")) == 1
        end

        # In the subproblems, whether a candidate is in service depends only on planning
        # variables, including the existing capacity carried over from stage 1.
        subproblems, linking = redirect_stdout(devnull) do
            GenX.init_benders_subproblems(setup,
                GenX.separate_inputs_stages_subperiods(inputs, settings_d), planning_variables,
                HiGHS.Optimizer)
        end
        for sp in subproblems
            names_sub = linking[sp[:subproblem_index]]
            for l in DISCRETE
                online = sp[:model][:eTransLineOnline][l]
                @test all(name(v) in names_sub for v in keys(online.terms))
                @test length(online.terms) == 2
            end
        end
    end
end

@testset "Dual dynamic programming rejects discrete transmission builds" begin
    mktempdir() do tmp
        case = make_case(joinpath(tmp, "case"); benders = 0, myopic = 0)
        @test_throws r"not supported by the dual dynamic programming" redirect_stdout(devnull) do
            run_genx_case!(case, HiGHS.Optimizer)
        end
    end
end

end # module TestMultiStageDiscreteTransmission
