@doc raw"""
	is_stage_linked(constraint_name::Symbol, key, linked_resources)

Return `true` when the existing-capacity constraint `constraint_name[key]` of a stage takes its
right-hand side from the previous stage. Transmission lines always do; resources only if they are
eligible for new capacity or retirement (`linked_resources = union(RET_CAP, NEW_CAP)` of the
current stage). This is the same rule as `fix_initial_investments`, used by the DDP and the
monolithic myopic loop.
"""
function is_stage_linked(constraint_name::Symbol, key, linked_resources)
	return constraint_name == :cExistingTransCap || key[1] in linked_resources
end

@doc raw"""
	value_at_solution(planning_sol::NamedTuple, x)

Evaluate the variable or affine expression `x` at a Benders planning solution, i.e. with every
variable replaced by its value in `planning_sol.values` (keyed by variable name).
"""
value_at_solution(planning_sol::NamedTuple, x) = value(v -> planning_sol.values[name(v)], x)

@doc raw"""
	carry_over_capacity_benders!(EP_cur::Model, EP_prev::Model, planning_sol_prev::NamedTuple,
		start_cap_d::Dict, inputs_cur::Dict)

Set the right-hand side of each existing-capacity constraint of the stage-``t`` Benders planning
problem `EP_cur` to the end-of-stage capacity of stage ``t-1``.

`start_cap_d` maps each total-capacity expression to its existing-capacity constraint
(`configure_ddp_dicts`). The end-of-stage capacity is the expression `EP_prev[e][y]` evaluated at
`planning_sol_prev`, the planning solution that Benders reported for stage ``t-1`` (its best upper
bound), not at the last solve of the `EP_prev` model, which can be a different point. A discrete
candidate line's capacity is rounded to a whole number of lines
([`carried_over_line_capacity`](@ref)).
"""
function carry_over_capacity_benders!(EP_cur::Model, EP_prev::Model, planning_sol_prev::NamedTuple,
		start_cap_d::Dict, inputs_cur::Dict)
	linked_resources = union(inputs_cur["RET_CAP"], inputs_cur["NEW_CAP"])

	for (e, c) in start_cap_d
		for y in keys(EP_cur[c])
			if is_stage_linked(c, y, linked_resources)
				capacity = value_at_solution(planning_sol_prev, EP_prev[e][y])
				if c == :cExistingTransCap
					capacity = carried_over_line_capacity(inputs_cur, y[1], capacity)
				end
				set_normalized_rhs(EP_cur[c][y], capacity)
			end
		end
	end
	return EP_cur
end

@doc raw"""
	carry_over_capacity_tracking_benders!(EP_cur::Model, EP_prev::Model,
		planning_sol_prev::NamedTuple, cap_track_d::Dict)

Set the right-hand side of the new- and retired-capacity tracking constraints of the stage-``t``
Benders planning problem `EP_cur` to the values that stage ``t-1`` reported, so that endogenous
retirements account for the capacity built and retired in every earlier stage.

`cap_track_d` maps each tracking variable to its tracking constraint (`configure_ddp_dicts`); the
retired-capacity pair is named with the `vRET`/`cRet` prefixes. Each constraint `c[y, p]`, with
``p < t``, takes the value of `v[y, p]` in `planning_sol_prev`, the planning solution that Benders
reported for stage ``t-1``.
"""
function carry_over_capacity_tracking_benders!(EP_cur::Model, EP_prev::Model,
		planning_sol_prev::NamedTuple, cap_track_d::Dict)
	for (v, c) in cap_track_d
		rv = Symbol("vRET", string(v)[2:end]) # Retired capacity tracking variable
		rc = Symbol("cRet", string(c)[2:end]) # Retired capacity tracking constraint

		for k in keys(EP_cur[c])
			y, p = k[1], k[2]
			set_normalized_rhs(EP_cur[c][y, p], value_at_solution(planning_sol_prev, EP_prev[v][y, p]))
			set_normalized_rhs(EP_cur[rc][y, p], value_at_solution(planning_sol_prev, EP_prev[rv][y, p]))
		end
	end
	return EP_cur
end

@doc raw"""
	benders_stage_converged(gap::Real, conv_tol::Real)

Return `true` if a Benders run ended with its relative gap within `conv_tol`, in either direction.

The Benders solver stops with the status `"NEGATIVE GAP"` whenever the gap is negative, which may
be rounding on bounds that have met, so the status alone does not say whether the run converged.
A larger negative gap means the upper bound fell below the lower bound, so the bounds are invalid.
"""
benders_stage_converged(gap::Real, conv_tol::Real) = abs(gap) <= conv_tol

@doc raw"""
	assert_benders_stage_has_plan(upper_bounds::Vector{<:Real}, stage::Union{Int, Nothing})

Raise an error if a Benders run ended without a finite upper bound, which means it never found a
plan the subproblems could operate. There is nothing to report or carry into the next stage then.
`stage` is the myopic stage the run solved, or `nothing` for a perfect-foresight run, which solves
every stage at once.
"""
function assert_benders_stage_has_plan(upper_bounds::Vector{<:Real}, stage::Union{Int, Nothing})
	if isempty(upper_bounds) || !isfinite(upper_bounds[end])
		where = stage === nothing ? "" : " at stage $stage"
		error("Benders found no feasible plan$where before stopping. " *
			  "Consider raising MaxIter or MaxCpuTime in benders_settings.yml, " *
			  "or check whether the $(stage === nothing ? "stages'" : "stage's") policies can be met.")
	end
	return nothing
end

@doc raw"""
	release_subproblems!(subproblems)

Free the subproblem models once a run has written them, or has stopped with an error. A `DArray`
is closed so that its parts are freed on the workers.
"""
release_subproblems!(subproblems::Vector{Dict{Any, Any}}) = empty!(subproblems)
release_subproblems!(subproblems::DistributedArrays.DArray) = close(subproblems)

@doc raw"""
	run_myopic_multistage_benders(outpath::AbstractString, inputs_d::Dict, setup::Dict, optimizer::Any)

Solve a myopic multi-stage case stage by stage with Benders decomposition, writing each stage's
results to `outpath/results_p$t` as soon as it is solved.

Each stage is an ordinary single-stage Benders problem: a planning problem over the stage's
investment decisions and one operational subproblem per representative period. Stage ``t``
starts from the capacities that stage ``t-1`` reported: after its planning problem is built, the
existing-capacity and capacity-tracking constraints take their right-hand sides from the previous
stage's planning solution (`carry_over_capacity_benders!`,
`carry_over_capacity_tracking_benders!`). The subproblems see the carried-over capacity through
the existing-capacity linking variables. Only one stage's subproblems are kept in memory.

A stage that does not converge does not stop the run: its plan is still carried into the next
stage, and the caller is expected to warn about it (see `benders_stage_converged`). A stage that
never found a feasible plan raises an error (see `assert_benders_stage_has_plan`).

Returns a `Dict` mapping each stage to its Benders termination status, final bounds and gap, and
whether it converged.
"""
function run_myopic_multistage_benders(outpath::AbstractString, inputs_d::Dict, setup::Dict,
		optimizer::Any)
	settings_d = setup["MultiStageSettingsDict"]
	@assert settings_d["Myopic"] == 1 "run_myopic_multistage_benders is only valid for myopic models. Update your settings to have Myopic: 1."

	num_stages = settings_d["NumStages"]
	validate_transmission_multistage(setup, inputs_d)
	start_cap_d, cap_track_d = configure_ddp_dicts(setup, inputs_d[1])

	stage_stats = Dict{Int, NamedTuple}()
	planning_prev, planning_sol_prev = nothing, nothing

	for t in 1:num_stages
		println("***********")
		println("Running stage $t with Benders decomposition...")
		println("***********")

		# Planning-problem construction reads the current stage (endogenous retirements), and so do
		# the output writers below.
		settings_d["CurStage"] = t
		inputs_t = inputs_d[t]

		benders_inputs = generate_benders_inputs(setup, inputs_t,
			separate_inputs_subperiods(inputs_t), optimizer)
		planning_problem = benders_inputs["planning_problem"]
		subproblems = benders_inputs["subproblems"]

		try
			if t > 1
				carry_over_capacity_benders!(planning_problem, planning_prev, planning_sol_prev,
					start_cap_d, inputs_t)
				carry_over_capacity_tracking_benders!(planning_problem, planning_prev,
					planning_sol_prev, cap_track_d)
			end

			results = MacroEnergySolvers.benders(planning_problem, subproblems,
				benders_inputs["planning_variables_sub"], setup)
			inputs_t["solve_time"] = results.cpu_time[end]
			assert_benders_stage_has_plan(results.UB_hist, t)

			# Re-solve the subproblems at the reported planning solution, so that the dispatch
			# written below belongs to the same plan as the capacities.
			subop_sol = MacroEnergySolvers.solve_subproblems(subproblems, results.planning_sol, true)
			results = (; results..., subop_sol = subop_sol)

			stage_stats[t] = (termination_status = results.termination_status,
				LB = results.LB_hist[end], UB = results.UB_hist[end], gap = results.gap_hist[end],
				converged = benders_stage_converged(results.gap_hist[end], setup[:ConvTol]),
				solve_time = results.cpu_time[end])

			write_benders_output(results, joinpath(outpath, "results_p$t"), setup, inputs_t,
				planning_problem, subproblems)

			planning_prev, planning_sol_prev = planning_problem, results.planning_sol
		finally
			# Free the stage's subproblems, on the workers too, even if the run stops with an error.
			release_subproblems!(subproblems)
		end
	end

	return stage_stats
end

#################################################################################################
# Perfect foresight
#################################################################################################

@doc raw"""
	stage_name_prefix(stage::Int)

Prefix of the names of the planning variables of `stage` in a perfect-foresight multi-stage
Benders planning problem, e.g. `p2_` for `p2_vCAP[1]`. The subproblems of that stage take the same
prefix for their linking variables, since Benders links variables by name.
"""
stage_name_prefix(stage::Int) = "p$(stage)_"

@doc raw"""
	stage_objective_factor(settings_d::Dict, inputs::Dict, stage::Int)

Return the factor ``DF_p \cdot OPEXMULT_p`` that brings the costs of `stage` to present value in a
perfect-foresight run, as in the objective of [`initialize_cost_to_go`](@ref). Investment costs
enter a stage's `eObj` divided by `OPEXMULT`, so they are only discounted.
"""
function stage_objective_factor(settings_d::Dict, inputs::Dict, stage::Int)
	DF = stage_discount_factor(settings_d["DiscountRate"], settings_d["StageLengths"], stage)
	return DF * inputs["OPEXMULT"]
end

@doc raw"""
	link_constraint_to!(c::ConstraintRef, x)

Turn the constraint `c`, of the form ``v = b``, into ``v = x``, where `x` is a variable, an affine
expression or a number. Used to make a stage's starting capacity equal to the previous stage's
end-of-stage capacity in the same model.
"""
function link_constraint_to!(c::ConstraintRef, x)
	ex = x isa Number ? AffExpr(Float64(x)) : 1.0 * x
	for (v, a) in ex.terms
		set_normalized_coefficient(c, v, normalized_coefficient(c, v) - a)
	end
	set_normalized_rhs(c, constant(ex))
	return c
end

@doc raw"""
	link_stages!(stage_objects::Vector, setup::Dict, inputs_d::Dict)

Link the stages of a perfect-foresight multi-stage Benders planning problem. For every stage
``t > 1``:

- each existing-capacity constraint that the DDP links (same rule, `is_stage_linked`) sets the
  stage's starting capacity equal to the end-of-stage capacity of stage ``t-1``, instead of the
  input value;
- each new- and retired-capacity tracking constraint for an earlier stage ``p < t`` sets the
  tracking variable equal to that of stage ``t-1``, instead of a fixed value.

These are the links that the DDP enforces by fixing right-hand sides between stages
(`fix_initial_investments`, `fix_capacity_tracking`), written here as constraints between the
stages of one model. `stage_objects[t]` holds the objects of stage ``t`` by name.
"""
function link_stages!(stage_objects::Vector, setup::Dict, inputs_d::Dict)
	validate_transmission_multistage(setup, inputs_d)
	start_cap_d, cap_track_d = configure_ddp_dicts(setup, inputs_d[1])

	for t in 2:length(stage_objects)
		cur, prev = stage_objects[t], stage_objects[t - 1]
		linked_resources = union(inputs_d[t]["RET_CAP"], inputs_d[t]["NEW_CAP"])

		for (e, c) in start_cap_d
			for y in keys(cur[c])
				if is_stage_linked(c, y, linked_resources)
					link_constraint_to!(cur[c][y], prev[e][y])
				end
			end
		end

		for (v, c) in cap_track_d
			rv = Symbol("vRET", string(v)[2:end]) # Retired capacity tracking variable
			rc = Symbol("cRet", string(c)[2:end]) # Retired capacity tracking constraint
			for k in keys(cur[c])
				y, p = k[1], k[2]
				link_constraint_to!(cur[c][y, p], prev[v][y, p])
				link_constraint_to!(cur[rc][y, p], prev[rv][y, p])
			end
		end
	end
	return stage_objects
end

@doc raw"""
	generate_multistage_planning_problem(setup::Dict, inputs_d::Dict, OPTIMIZER)

Build the Benders planning problem of a perfect-foresight multi-stage run: the planning problems
of all stages in one model, linked by [`link_stages!`](@ref), with one `vTHETA` per subproblem of
every stage.

Each stage is built by `planning_model!` as in a single-stage run. Its variables are then renamed
with [`stage_name_prefix`](@ref), and its objects are moved out of the model's object dictionary
into `EP.ext[:benders_stage_objects][t]`, so that the next stage can be built under the same names.
[`activate_stage!`](@ref) registers one stage's objects again for the output writers. Only
`vZERO`, `vTHETA` and `eAvailableCapacity` stay registered throughout.

The objective is ``\sum_t ObjScale \cdot DF_t \cdot OPEXMULT_t \cdot eObj_t + \sum_k vTHETA_k``,
the present value of every stage's planning costs, as in the DDP. The subproblems carry the same
stage factor (`BendersObjFactor`), so each `vTHETA` is a present value as well, and so is its lower
bound with markets ([`set_market_theta_lb!`](@ref)).
"""
function generate_multistage_planning_problem(setup::Dict, inputs_d::Dict, OPTIMIZER::MOI.OptimizerWithAttributes)
	settings_d = setup["MultiStageSettingsDict"]
	num_stages = settings_d["NumStages"]

	EP = Model(OPTIMIZER)
	if setup["EnableJuMPStringNames"] == 0
		@warn "Benders decomposition is not compatible with EnableJuMPStringNames == 0. Using string names by default"
	end

	# Shared by all stages: it only stands for zero.
	@variable(EP, vZERO == 0)

	stage_objects = Vector{Dict{Symbol, Any}}(undef, num_stages)
	present_value_cost = AffExpr(0.0)
	for t in 1:num_stages
		check_benders_supported(setup, inputs_d[t])
		# Endogenous retirements read the current stage.
		settings_d["CurStage"] = t

		existing = Set(all_variables(EP))
		EP[:eObj] = AffExpr(0.0)
		planning_model!(EP, setup, inputs_d[t])

		prefix = stage_name_prefix(t)
		for v in all_variables(EP)
			# Benders links by name, so every planning variable needs a distinct one.
			v in existing && continue
			isempty(name(v)) && error("Benders cannot link an unnamed planning variable (stage $t).")
			set_name(v, prefix * name(v))
		end

		stage_objects[t] = Dict{Symbol, Any}(k => obj for (k, obj) in object_dictionary(EP) if k != :vZERO)
		for k in keys(stage_objects[t])
			unregister(EP, k)
		end
		add_to_expression!(present_value_cost, stage_objective_factor(settings_d, inputs_d[t], t),
			stage_objects[t][:eObj])
	end

	link_stages!(stage_objects, setup, inputs_d)

	number_of_subproblems = sum(inputs_d[t]["REP_PERIOD"] for t in 1:num_stages)
	@variable(EP, vTHETA[1:number_of_subproblems] >= setup[:ThetaLB])
	# Market sales can make a subproblem's objective negative: see generate_planning_problem. The
	# subproblems are numbered stage by stage, as in separate_inputs_stages_subperiods.
	if setup["Markets"] == 1
		first_k = 1
		for t in 1:num_stages
			last_k = first_k + inputs_d[t]["REP_PERIOD"] - 1
			set_market_theta_lb!(vTHETA[first_k:last_k], inputs_d[t], setup,
				stage_objective_factor(settings_d, inputs_d[t], t))
			first_k = last_k + 1
		end
	end
	# vTHETA enters with coefficient 1: see generate_planning_problem.
	@objective(EP, Min, setup["ObjScale"] * present_value_cost + sum(vTHETA))

	EP[:eAvailableCapacity] = Dict()
	for t in 1:num_stages
		register_planning_capacity!(EP[:eAvailableCapacity], stage_objects[t])
	end

	EP.ext[:benders_stage_objects] = stage_objects
	return EP
end

@doc raw"""
	activate_stage!(EP::Model, stage::Int)

Register the objects of `stage` of a perfect-foresight multi-stage Benders planning problem under
their usual names (e.g. `EP[:eTotalCap]`), replacing those of any other stage, so that the output
writers can read that stage as if it were a single-stage planning problem. Returns `EP`.
"""
function activate_stage!(EP::Model, stage::Int)
	stage_objects = EP.ext[:benders_stage_objects]
	for objects in stage_objects, k in keys(objects)
		haskey(EP, k) && unregister(EP, k)
	end
	for (k, obj) in stage_objects[stage]
		EP[k] = obj
	end
	return EP
end

@doc raw"""
	init_multistage_planning_problem(setup::Dict, inputs_d::Dict, optimizer)

Configure the planning solver and build the perfect-foresight planning problem
([`generate_multistage_planning_problem`](@ref)). Returns the model and the names of its planning
variables (all variables except `vZERO` and `vTHETA`), as [`init_planning_problem`](@ref) does.
"""
function init_multistage_planning_problem(setup::Dict, inputs_d::Dict, optimizer::Any)
	OPTIMIZER = configure_benders_planning_solver(setup["settings_path"], optimizer)
	EP = generate_multistage_planning_problem(setup, inputs_d, OPTIMIZER)
	varnames = name.(setdiff(all_variables(EP), [EP[:vZERO]; EP[:vTHETA]]))
	set_silent(EP)
	return EP, varnames
end

@doc raw"""
	separate_inputs_stages_subperiods(inputs_d::Dict, settings_d::Dict)

Split the inputs of every stage into one dictionary per representative period
([`separate_inputs_subperiods`](@ref)), numbered ``k = 1, …, K`` across all stages, stage by
stage. Each one records its `Stage`, its global `SubproblemIndex` ``k`` (its `vTHETA`), the name
prefix of its stage's planning variables, and the stage factor its operating costs are
multiplied by (`BendersObjFactor`). `SubPeriod` stays the representative period within the
stage, since the subperiod constraints are indexed by it.
"""
function separate_inputs_stages_subperiods(inputs_d::Dict, settings_d::Dict)
	inputs_decomp = Dict{Int, Any}()
	k = 0
	for t in 1:settings_d["NumStages"]
		factor = stage_objective_factor(settings_d, inputs_d[t], t)
		stage_decomp = separate_inputs_subperiods(inputs_d[t])
		for w in 1:inputs_d[t]["REP_PERIOD"]
			k += 1
			inputs_w = stage_decomp[w]
			inputs_w["Stage"] = t
			inputs_w["SubproblemIndex"] = k
			inputs_w["BendersNamePrefix"] = stage_name_prefix(t)
			inputs_w["BendersObjFactor"] = factor
			inputs_decomp[k] = inputs_w
		end
	end
	return inputs_decomp
end

@doc raw"""
	run_perfect_foresight_multistage_benders(outpath::AbstractString, inputs_d::Dict, setup::Dict, optimizer::Any)

Solve a perfect-foresight multi-stage case with one Benders run, and write each stage's results to
`outpath/results_p$t`.

The planning problem holds the investment decisions of every stage, linked as the DDP links them
([`generate_multistage_planning_problem`](@ref)); there is one operational subproblem per
representative period of every stage, its costs discounted to present value. Benders therefore
minimizes the same total cost as the DDP, but in a single run whose gap bounds the whole
multi-stage problem. `ConvergenceTolerance` in `multi_stage_settings.yml` is a DDP setting and is
not used; the tolerance is `ConvTol` in `benders_settings.yml`.

Returns the Benders termination status, final bounds and gap, whether it converged, and the solve
time.
"""
function run_perfect_foresight_multistage_benders(outpath::AbstractString, inputs_d::Dict,
		setup::Dict, optimizer::Any)
	settings_d = setup["MultiStageSettingsDict"]
	@assert settings_d["Myopic"] == 0 "run_perfect_foresight_multistage_benders is only valid for perfect-foresight models. Update your settings to have Myopic: 0."
	num_stages = settings_d["NumStages"]

	planning_problem, planning_variables = init_multistage_planning_problem(setup, inputs_d, optimizer)
	subproblems, planning_variables_sub = init_benders_subproblems(setup,
		separate_inputs_stages_subperiods(inputs_d, settings_d), planning_variables, optimizer)

	local results
	try
		results = MacroEnergySolvers.benders(planning_problem, subproblems, planning_variables_sub, setup)
		assert_benders_stage_has_plan(results.UB_hist, nothing)

		# Re-solve the subproblems at the reported planning solution, so that the dispatch written
		# below belongs to the same plan as the capacities.
		subop_sol = MacroEnergySolvers.solve_subproblems(subproblems, results.planning_sol, true)
		results = (; results..., subop_sol = subop_sol)

		for t in 1:num_stages
			# The output writers read the current stage, and the stage's objects under their usual names.
			settings_d["CurStage"] = t
			inputs_d[t]["solve_time"] = results.cpu_time[end]
			activate_stage!(planning_problem, t)
			write_benders_output(results, joinpath(outpath, "results_p$t"), setup, inputs_d[t],
				planning_problem, subproblems; stage = t)
		end
	finally
		# Free the subproblems, on the workers too, even if the run stops with an error.
		release_subproblems!(subproblems)
	end

	return (termination_status = results.termination_status,
		LB = results.LB_hist[end], UB = results.UB_hist[end], gap = results.gap_hist[end],
		converged = benders_stage_converged(results.gap_hist[end], setup[:ConvTol]),
		solve_time = results.cpu_time[end])
end
