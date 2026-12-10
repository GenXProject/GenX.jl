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
bound), not at the last solve of the `EP_prev` model, which can be a different point.
"""
function carry_over_capacity_benders!(EP_cur::Model, EP_prev::Model, planning_sol_prev::NamedTuple,
		start_cap_d::Dict, inputs_cur::Dict)
	linked_resources = union(inputs_cur["RET_CAP"], inputs_cur["NEW_CAP"])

	for (e, c) in start_cap_d
		for y in keys(EP_cur[c])
			if is_stage_linked(c, y, linked_resources)
				set_normalized_rhs(EP_cur[c][y], value_at_solution(planning_sol_prev, EP_prev[e][y]))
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
	assert_benders_stage_has_plan(upper_bounds::Vector{<:Real}, stage::Int)

Raise an error if a Benders run ended without a finite upper bound, which means it never found a
plan the subproblems could operate. There is nothing to report or carry into the next stage then.
"""
function assert_benders_stage_has_plan(upper_bounds::Vector{<:Real}, stage::Int)
	if isempty(upper_bounds) || !isfinite(upper_bounds[end])
		error("Benders found no feasible plan at stage $stage before stopping. " *
			  "Consider raising MaxIter or MaxCpuTime in benders_settings.yml, " *
			  "or check whether the stage's policies can be met.")
	end
	return nothing
end

@doc raw"""
	release_subproblems!(subproblems)

Free the subproblem models of a stage that has been solved and written. A `DArray` is closed so
that its parts are freed on the workers.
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

		# Re-solve the subproblems at the reported planning solution, so that the dispatch written
		# below belongs to the same plan as the capacities.
		subop_sol = MacroEnergySolvers.solve_subproblems(subproblems, results.planning_sol, true)
		results = (; results..., subop_sol = subop_sol)

		stage_stats[t] = (termination_status = results.termination_status,
			LB = results.LB_hist[end], UB = results.UB_hist[end], gap = results.gap_hist[end],
			converged = benders_stage_converged(results.gap_hist[end], setup[:ConvTol]),
			solve_time = results.cpu_time[end])

		write_benders_output(results, joinpath(outpath, "results_p$t"), setup, inputs_t,
			planning_problem, subproblems)

		release_subproblems!(subproblems)
		planning_prev, planning_sol_prev = planning_problem, results.planning_sol
	end

	return stage_stats
end
