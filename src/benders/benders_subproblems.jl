
@doc raw"""
	generate_operation_subproblem(setup, inputs, OPTIMIZER)

Build and return a single Benders operational (subproblem) JuMP model for one
representative period.

Calls `operation_model!` to add all operational variables and constraints, then sets
the objective to minimize operational cost scaled by `setup["ObjScale"]`, and by
`inputs["BendersObjFactor"]` when present: in a perfect-foresight multi-stage run that is the
stage's discount factor times its operating-cost multiplier, so that every subproblem's cost is
on the planning problem's present-value basis.  The planning/linking variables are left free at
this stage; bounds and objective coefficients are removed in `init_subproblem`.
"""
function generate_operation_subproblem(setup::Dict, inputs::Dict, OPTIMIZER::MOI.OptimizerWithAttributes)
    ## Start pre-solve timer
    presolver_start_time = time()
    EP = Model(OPTIMIZER)

    # Introduce dummy variable fixed to zero to ensure that expressions like eTotalCap,
    # eTotalCapCharge, eTotalCapEnergy and eAvail_Trans_Cap all have a JuMP variable
    @variable(EP, vZERO==0)

    # Initialize Objective Function Expression
    EP[:eObj] = AffExpr(0.0)

    operation_model!(EP,setup,inputs)

    ## Define the objective function
    @objective(EP, Min, setup["ObjScale"] * get(inputs, "BendersObjFactor", 1.0) * EP[:eObj])

    ## Record pre-solver time
    presolver_time = time() - presolver_start_time

    return EP
end

@doc raw"""
	init_subproblem(setup, inputs, OPTIMIZER, planning_variables)

Initialize a single Benders subproblem and return `(EP, planning_variables_sub)`.

Builds the operational model, then strips bounds and zeros out the objective coefficient
for every variable whose name appears in `planning_variables`.  This makes those
variables pure parameters (fixed by the master each iteration) rather than degrees of
freedom of the subproblem.  Returns the modified model and the subset of
`planning_variables` that are actually present in this subproblem.

When the planning problem holds several stages, its variable names carry a stage prefix
(`inputs["BendersNamePrefix"]`, e.g. `p2_`). A subproblem variable links when its name with that
prefix is a planning variable, and is renamed to the prefixed name so that the two match.
"""
function init_subproblem(setup::Dict, inputs::Dict, OPTIMIZER::MOI.OptimizerWithAttributes,planning_variables::Vector{String})
    EP = generate_operation_subproblem(setup, inputs, OPTIMIZER)

    set_silent(EP)

    prefix = get(inputs, "BendersNamePrefix", "")
    planning_names = Set(planning_variables)
    planning_variables_sub = String[]
    for v in all_variables(EP)
        # An unnamed variable cannot be matched by name.
        isempty(name(v)) && continue
        linked_name = prefix * name(v)
        if linked_name in planning_names
            isempty(prefix) || set_name(v, linked_name)
            push!(planning_variables_sub, linked_name)
        end
    end

	for sv in planning_variables_sub
		if has_lower_bound(variable_by_name(EP,sv))
			delete_lower_bound(variable_by_name(EP,sv))
		end
		if has_upper_bound(variable_by_name(EP,sv))
			delete_upper_bound(variable_by_name(EP,sv))
		end
		set_objective_coefficient(EP,variable_by_name(EP,sv),0)
	end

    return EP, planning_variables_sub
end

@doc raw"""
	init_local_subproblems!(setup, inputs_local, subproblems_local, planning_variables, OPTIMIZER)

Initialize a set of Benders subproblems in-place on a single worker.

Iterates over `inputs_local` (one entry per representative subperiod assigned to this
worker), calls `init_subproblem` for each, and stores the resulting JuMP model,
linking variable names, subproblem index and subperiod into the corresponding entry of
`subproblems_local` (and the stage, in a perfect-foresight multi-stage run).  Mutates
`subproblems_local` directly; returns nothing.
"""
function init_local_subproblems!(setup::Dict,inputs_local::Vector{Dict{Any,Any}},subproblems_local::Vector{Dict{Any,Any}},planning_variables::Vector{String},OPTIMIZER::MOI.OptimizerWithAttributes)

    nW = length(inputs_local)

    for i=1:nW
		EP, planning_variables_sub = init_subproblem(setup,inputs_local[i],OPTIMIZER,planning_variables);
        subproblems_local[i][:model] = EP;
        subproblems_local[i][:linking_variables_sub] = planning_variables_sub
        # The subproblem index numbers subproblems across all stages in a perfect-foresight
        # multi-stage run; the subperiod is the representative period within its stage.
        subproblems_local[i][:subproblem_index] = get(inputs_local[i], "SubproblemIndex", inputs_local[i]["SubPeriod"])
        subproblems_local[i][:subperiod] = inputs_local[i]["SubPeriod"]
        haskey(inputs_local[i], "Stage") && (subproblems_local[i][:stage] = inputs_local[i]["Stage"])
    end
end

@doc raw"""
	init_sequential_subproblems(setup, inputs_decomp, planning_variables, optimizer)

Initialize all Benders subproblems as a plain `Vector{Dict}` on the current process.

Used when `nworkers() == 1` (no extra Julia workers are available).  Avoids routing every
subproblem solve through Julia's distributed message-passing infrastructure
(`@fetchfrom 1 / @spawnat 1`), which can deadlock when the LP solver (e.g. HiGHS IPM)
spawns OpenMP threads that interfere with Julia's cooperative task scheduler.

Returns `(subproblems, planning_variables_sub)` with the same semantics as
`init_dist_subproblems`: `subproblems` is a `Vector{Dict}` accepted by the
`solve_subproblems(::Vector{Dict}, ...)` method in `MacroEnergySolvers`, and
`planning_variables_sub` is a `Dict` mapping subproblem index to its linking variable names.
"""
function init_sequential_subproblems(setup::Dict, inputs_decomp::Dict, planning_variables::Vector{String}, optimizer::Any)

    subproblem_generation_time = time()

    SUBPROB_OPTIMIZER = configure_benders_subprob_solver(setup["settings_path"], optimizer)

    # Build an ordered list of per-subperiod inputs matching DArray index order (1..n).
    inputs_list = [inputs_decomp[w] for w in sort(collect(keys(inputs_decomp)))]
    n = length(inputs_list)
    subproblems = [Dict{Any,Any}() for _ in 1:n]

    init_local_subproblems!(setup, inputs_list, subproblems, planning_variables, SUBPROB_OPTIMIZER)

    planning_variables_sub = get_local_planning_variables(subproblems)

    subproblem_generation_time = time() - subproblem_generation_time
    println("Sequential operational subproblems generation took $subproblem_generation_time seconds")

    return subproblems, planning_variables_sub
end

@doc raw"""
	init_dist_subproblems(setup, inputs_decomp, planning_variables, optimizer)

Initialize all Benders subproblems as a `DistributedArrays.DArray` across available workers.

Distributes subperiod inputs across workers, spawning `init_local_subproblems!` on each
worker with only that worker's slice of `inputs_decomp` (avoiding serialisation of the
full dataset to every worker).  After initialisation, collects the per-subperiod
linking variable names into a merged `Dict` and returns
`(subproblems_all, planning_variables_sub)` where `planning_variables_sub` maps
subproblem index to the linking variable names present in that subproblem.
"""
function init_dist_subproblems(setup::Dict, inputs_decomp::Dict, planning_variables::Vector{String}, optimizer::Any)

    ##### Initialize a distributed arrays of JuMP models
	## Start pre-solve timer
	subproblem_generation_time = time()

    subproblems_all = distribute([Dict() for i in 1:length(inputs_decomp)]);

    p_id = workers();
    np_id = length(p_id);

    # Pre-compute the DArray partition on the master so each worker only receives its own
    # slice of inputs_decomp rather than the full dictionary.  Capturing the full
    # inputs_decomp in every @spawnat closure would serialise all subperiod data (potentially
    # hundreds of GB) for each of the np_id workers, causing an apparent hang.
    da_pids    = vec(subproblems_all.pids)
    da_indices = vec(subproblems_all.indices)
    pid_to_range = Dict(da_pids[k] => da_indices[k][1] for k in 1:length(da_pids))

    init_futures = Vector{Future}(undef, np_id)
    for k in 1:np_id
        p = p_id[k]
        # Extract only this worker's subperiod inputs here on the master.
        W_local      = get(pid_to_range, p, 1:0)
        inputs_local = [inputs_decomp[idx] for idx in W_local]
        init_futures[k] = @spawnat p begin
			SUBPROB_OPTIMIZER = configure_benders_subprob_solver(setup["settings_path"], optimizer);
            init_local_subproblems!(setup,inputs_local,localpart(subproblems_all),planning_variables,SUBPROB_OPTIMIZER);
            return (worker = myid(), n_local = length(inputs_local))
        end
    end

    for k in 1:np_id
        p = p_id[k]
        result = fetch(init_futures[k])
    end

    planning_variables_sub = [Dict() for k in 1:np_id];

    @sync for k in 1:np_id
              @async planning_variables_sub[k]= @fetchfrom p_id[k] get_local_planning_variables(localpart(subproblems_all))
    end

	planning_variables_sub = merge(planning_variables_sub...);

    ## Record pre-solver time
	subproblem_generation_time = time() - subproblem_generation_time
	println("Distributed operational subproblems generation took $subproblem_generation_time seconds")

    return subproblems_all,planning_variables_sub

end

@doc raw"""
	add_dcopf_to_local_subproblems!(subproblems_local, inputs_local, setup)

Add DC-OPF constraints in-place to the subproblems held on one worker.

`inputs_local` maps subperiod index → that subperiod's `inputs` dict; each subproblem is
matched to its inputs via `:subproblem_index`.
"""
function add_dcopf_to_local_subproblems!(subproblems_local::Vector{Dict{Any,Any}}, inputs_local::Dict, setup::Dict)
    for sp in subproblems_local
        dcopf_transmission!(sp[:model], inputs_local[sp[:subproblem_index]], setup)
    end
    return nothing
end

@doc raw"""
	add_dcopf_to_subproblems!(subproblems, inputs_decomp, setup)

Add the DC-OPF constraints to already-built Benders operational subproblems, in place.

Used when a run first solves the transport (no DC-OPF) relaxation and then continues with
DC-OPF: the subproblems were built with `DC_OPF = 0`, so `dcopf_transmission!` still has to be
applied to each of them.  The subproblems are not rebuilt — `dcopf_transmission!` only adds
`vANGLE` and the flow–angle constraints to the existing JuMP models.  Call with `setup["DC_OPF"]`
already set to 1.

Nothing else has to be updated: the DC-OPF variables and constraints are purely operational, and
the linking variables (`vNEW_TRANS_CAP`, `vNEW_TRANS_LINES`) already exist in every subproblem
via `transmission_capacity_decisions!`, so `planning_variables_sub` is unchanged and the master's
accumulated cuts stay valid (the transport model is a relaxation of DC-OPF, so its cuts remain
valid underestimators of the DC-OPF recourse cost).

Dispatches on the subproblem container: for a `DArray` the work is spawned on the worker that
owns each subproblem, and only that worker's slice of `inputs_decomp` is shipped to it.
"""
function add_dcopf_to_subproblems!(subproblems::Vector{Dict{Any,Any}}, inputs_decomp::Dict, setup::Dict)
    add_dcopf_to_local_subproblems!(subproblems, inputs_decomp, setup)
    return nothing
end

function add_dcopf_to_subproblems!(subproblems::DistributedArrays.DArray, inputs_decomp::Dict, setup::Dict)

    da_pids = vec(subproblems.pids)
    da_indices = vec(subproblems.indices)
    pid_to_range = Dict(da_pids[k] => da_indices[k][1] for k in 1:length(da_pids))

    futures = Future[]
    for p in workers()
        # Extract only this worker's subperiod inputs here on the master, as in init_dist_subproblems.
        W_local = get(pid_to_range, p, 1:0)
        inputs_local = Dict(w => inputs_decomp[w] for w in W_local)
        push!(futures,
            @spawnat p add_dcopf_to_local_subproblems!(localpart(subproblems), inputs_local, setup))
    end
    foreach(fetch, futures)

    return nothing
end

@doc raw"""
    configure_benders_subprob_solver(solver_settings_path, optimizer)

Return a solver `OptimizerWithAttributes` for Benders operational subproblems.

Looks first for `{solver}_benders_subprob_settings.yml` in `solver_settings_path`,
falling back to `{solver}_settings.yml`.
"""
function configure_benders_subprob_solver(solver_settings_path::String, optimizer::Any)
    solver_name = infer_solver(optimizer)
    benders_file = joinpath(solver_settings_path, "$(solver_name)_benders_subprob_settings.yml")
    std_file     = joinpath(solver_settings_path, "$(solver_name)_settings.yml")
    settings_file = isfile(benders_file) ? benders_file : std_file
    @info "Benders subproblem solver: $solver_name (settings from $(basename(settings_file)))"
    return _benders_configure_solver(settings_file, optimizer, solver_name)
end

@doc raw"""
	get_local_planning_variables(subproblems_local)

Return a `Dict` mapping each subproblem index to its linking variable name vector.

Iterates over the local subproblem entries on a worker and collects the
`:linking_variables_sub` field stored by `init_local_subproblems!`, keyed by
`:subproblem_index`.
"""
function get_local_planning_variables(subproblems_local::Vector{Dict{Any,Any}})

    local_variables=Dict();

    for m in subproblems_local
		w = m[:subproblem_index];
        local_variables[w] = m[:linking_variables_sub]
    end

    return local_variables

end
