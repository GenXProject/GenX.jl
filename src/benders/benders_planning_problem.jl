@doc raw"""
	generate_planning_problem(setup, inputs, OPTIMIZER)

Build and return the Benders master (planning) JuMP model.

Calls `planning_model!` to add capacity expansion variables and constraints, then adds one
recourse-value variable `vTHETA[w]` per representative period and minimizes total fixed cost
plus the sum of those recourse approximations.  Also constructs the dictionary 
`eAvailableCapacity` (mapping of all new capacity variables) used by
the Benders algorithm in MacroEnergySolvers.jl.

Raises an error if retrofits or modeling to generate alternatives are enabled, as these are not
yet compatible with Benders decomposition. In multi-stage runs it builds the planning problem of
the current stage (`setup["MultiStageSettingsDict"]["CurStage"]`).
"""
function generate_planning_problem(setup::Dict, inputs::Dict, OPTIMIZER::MOI.OptimizerWithAttributes)

    ## Start pre-solve timer
    presolver_start_time = time()
    EP = Model(OPTIMIZER)

	if setup["EnableJuMPStringNames"] == 0
		@warn "Benders decomposition is not compatible with EnableJuMPStringNames == 0. Using string names by default"
	end

    # Introduce dummy variable fixed to zero to ensure that expressions like eTotalCap,
    # eTotalCapCharge, eTotalCapEnergy and eAvail_Trans_Cap all have a JuMP variable
    @variable(EP, vZERO==0)

	check_benders_supported(setup, inputs)

    # Initialize Objective Function Expression
    EP[:eObj] = AffExpr(0.0)

    planning_model!(EP,setup,inputs)

    @variable(EP,vTHETA[1:inputs["REP_PERIOD"]]>=setup[:ThetaLB])

    # Market sales can make a subperiod's operational cost negative, so ThetaLB (0 by default)
    # would cut off feasible solutions
    if setup["Markets"] == 1
        set_market_theta_lb!(EP, inputs, setup)
    end

    ## Define the objective function
    # Each vTHETA[w] approximates subproblem w's objective, which already includes ObjScale
    # (generate_operation_subproblem), so it enters with coefficient 1. The Benders solver also
    # recovers the planning cost as the objective minus sum(vTHETA), which needs that coefficient.
    @objective(EP, Min, setup["ObjScale"]*EP[:eObj] + sum(vTHETA))

	# eAvailableCapacity maps an integer index to each individual capacity decision variable
	# appearing in the total-capacity expressions. MacroEnergySolvers consumes it via
	# values(EP[:eAvailableCapacity]) to detect/clamp negative capacities (benders/planning.jl).
	EP[:eAvailableCapacity] = Dict()
	register_planning_capacity!(EP[:eAvailableCapacity], EP)

    ## Record pre-solver time
    presolver_time = time() - presolver_start_time

    return EP
end

@doc raw"""
	set_market_theta_lb!(EP, inputs, setup)
	set_market_theta_lb!(thetas, inputs, setup, stage_factor)

Lower the bound on each recourse variable `vTHETA[w]` so that it stays valid when the market makes
the operational cost of subperiod `w` negative.

Apart from the market, the subproblem cost is a sum of non-negative costs. The market can lower it
by at most the revenue from selling at positive prices and buying at negative prices, both at their
limits: with `MarketDualFlow: 1`, which Benders requires, a zone can buy and sell in the same hour.
`vTHETA[w]` approximates the subproblem objective, which is that cost times `ObjScale` ``s``, and in
a perfect-foresight multi-stage run also times its stage's factor ``f`` (`BendersObjFactor`), so

```math
\theta_w \geq -s f \sum_{t \in \mathcal{T}_w} \omega_t \sum_{z \in \mathcal{M}} \left( \max(\pi^{sell}_{z,t}, 0) \, \overline{\Theta}^{Mkt}_{z} + \max(-\pi^{buy}_{z,t}, 0) \, \overline{\Pi}^{Mkt}_{z} \right)
```

The bound on `vTHETA[w]` is set to the smaller of this value and `setup[:ThetaLB]`. The first method
sets it on `EP[:vTHETA]`, with ``f = 1``; the second on `thetas`, the `vTHETA` variables of one
stage in the order of its subperiods, with ``f`` = `stage_factor`.
"""
function set_market_theta_lb!(EP::Model, inputs::Dict, setup::Dict)
	set_market_theta_lb!(EP[:vTHETA], inputs, setup, 1.0)
end

function set_market_theta_lb!(thetas::AbstractVector{VariableRef}, inputs::Dict, setup::Dict,
	stage_factor::Real)
	H = inputs["hours_per_subperiod"]
	MZ = inputs["MZ"]
	for w in 1:inputs["REP_PERIOD"]
		Tw = ((w - 1) * H + 1):(w * H)
		max_revenue = sum(inputs["omega"][t] *
			(max(inputs["Market_SellPrices"][m, t], 0.0) * inputs["Mrkt_Max_Sell"][m] +
			 max(-inputs["Market_BuyPrices"][m, t], 0.0) * inputs["Mrkt_Max_Buy"][m])
			for m in MZ, t in Tw; init = 0.0)
		set_lower_bound(thetas[w],
			min(setup[:ThetaLB], -setup["ObjScale"] * stage_factor * max_revenue))
	end
	return nothing
end

@doc raw"""
	check_benders_supported(setup::Dict, inputs::Dict)

Raise an error for the features Benders decomposition does not support yet: retrofits, modeling
to generate alternatives, integer unit commitment (`UCommit: 1`), and markets without
`MarketDualFlow: 1`, whose subproblems would have binary variables.
"""
function check_benders_supported(setup::Dict, inputs::Dict)
	if !isempty(inputs["RETROFIT_OPTIONS"])
		error("Benders not yet supported with retrofits")
	elseif setup["ModelingToGenerateAlternatives"] > 0
		error("MGA and Benders are not integrated yet.")
	elseif setup["UCommit"] == 1
		error("User has set UCommit to 1. Benders decomposition is not compatible with UCommit == 1 because the subproblems will have binary variables. Please set UCommit to 0 or 2 to use Benders. ")
	elseif setup["Markets"] == 1 && setup["MarketDualFlow"] == 0
		error("User has set MarketDualFlow to 0. Benders decomposition is not compatible with MarketDualFlow == 0 because the subproblems will have binary variables. Please set MarketDualFlow to 1 to use Benders. ")
	end
	return nothing
end

@doc raw"""
	register_planning_capacity!(registry::Dict, objects)

Add every capacity decision variable of a planning problem to `registry` (`eAvailableCapacity`):
the variables in the total-capacity expressions (e.g. `vCAP`, `vRETCAP`) and the new
transmission capacity variables. `objects` is the planning model, or a `Dict` of the objects of
one stage of a perfect-foresight multi-stage planning problem.
"""
function register_planning_capacity!(registry::Dict, objects)
	register_capacity_variables!(registry, objects[:eTotalCap])
	for sym in (:eTotalCap_AllamcycleLOX, :eTotalCapCharge, :eTotalCapEnergy)
		haskey(objects, sym) && register_capacity_variables!(registry, objects[sym])
	end

	# vNEW_TRANS_CAP and vNEW_TRANS_LINES are already containers of variables.
	for sym in (:vNEW_TRANS_CAP, :vNEW_TRANS_LINES)
		haskey(objects, sym) && register_capacity_variables!(registry, objects[sym])
	end
	return registry
end

@doc raw"""
	register_capacity_variables!(registry::Dict, capacity)

Add every variable appearing in the total-capacity entries of `capacity` to `registry`, keyed by
consecutive integers. An entry is usually an affine expression, but for a resource that can be
neither built nor retired it is a bare variable (multi-stage existing capacity) or a constant,
which has no variables to register.
"""
function register_capacity_variables!(registry::Dict, capacity)
	for cap_exp in capacity
		variables = cap_exp isa AbstractVariableRef ? (cap_exp,) :
					cap_exp isa GenericAffExpr ? keys(cap_exp.terms) : ()
		for v in variables
			registry[length(registry) + 1] = v
		end
	end
	return registry
end

@doc raw"""
	init_planning_problem(setup, inputs, optimizer)

Initialize the Benders master problem and return `(EP, varnames)`.

Configures the planning solver via `configure_benders_planning_solver`, builds the model
with `generate_planning_problem`, and returns the JuMP model together with the names of all
decision variables except `vZERO` and `vTHETA` (i.e., the linking/planning variables that
will be fixed in subproblems).
"""
function init_planning_problem(setup::Dict, inputs::Dict, optimizer::Any)

    OPTIMIZER = configure_benders_planning_solver(setup["settings_path"], optimizer);

    EP = generate_planning_problem(setup, inputs, OPTIMIZER);

	varnames = name.(setdiff(all_variables(EP), [EP[:vZERO]; EP[:vTHETA]]));

	set_silent(EP);

    return EP, varnames

end

@doc raw"""
    configure_benders_planning_solver(solver_settings_path, optimizer)

Return a solver `OptimizerWithAttributes` for the Benders planning (master) problem.

Looks first for `{solver}_benders_planning_settings.yml` in `solver_settings_path`,
falling back to `{solver}_settings.yml`. Supports any solver that GenX's
`configure_solver` infrastructure supports (HiGHS, Gurobi, CPLEX, Clp, Cbc, SCIP).
"""
function configure_benders_planning_solver(solver_settings_path::String, optimizer::Any)
    solver_name = infer_solver(optimizer)
    benders_file = joinpath(solver_settings_path, "$(solver_name)_benders_planning_settings.yml")
    std_file     = joinpath(solver_settings_path, "$(solver_name)_settings.yml")
    settings_file = isfile(benders_file) ? benders_file : std_file
    @info "Benders planning solver: $solver_name (settings from $(basename(settings_file)))"
    return _benders_configure_solver(settings_file, optimizer, solver_name)
end

@doc raw"""
	_benders_configure_solver(settings_file, optimizer, solver_name)

Private helper: look up `solver_name` in `_SOLVER_CONFIGURE_FUNCTIONS` and call the
matching solver-specific configure function with `settings_file` and `optimizer`.
Raises an error listing supported solvers if `solver_name` is not recognised.
"""
function _benders_configure_solver(settings_file::String, optimizer::Any, solver_name::String)
    configure_fn = get(_SOLVER_CONFIGURE_FUNCTIONS, solver_name, nothing)
    if isnothing(configure_fn)
        supported = join(sort(collect(keys(_SOLVER_CONFIGURE_FUNCTIONS))), ", ")
        error("Solver '$solver_name' is not supported for Benders decomposition. Supported solvers: $supported")
    end
    return configure_fn(settings_file, optimizer)
end

@doc raw"""
	update_with_planning_solution!(planning_problem, planning_variable_values)

Fix every planning variable in `planning_problem` to the value supplied in
`planning_variable_values` (a `Dict` mapping variable name → value), then re-solve
the model.  Used after Benders convergence to realign the planning problem with a
specific first-stage solution (e.g. the best incumbent) so that capacity and
dual-based outputs are read from that solution rather than the last master solve.

If the fixed re-solve does not yield a primal solution (e.g. a numerically infeasible
fixing), the fixings are reverted and the model is re-solved unfixed so that the
caller is left with a usable solution instead of an empty one. Returns `true` when the
planning problem holds a primal solution at the requested values, `false` otherwise.
"""
function update_with_planning_solution!(planning_problem::JuMP.Model, planning_variable_values::Dict)
	# Fix the planning variables, remembering their prior lower bounds so the fixing can
	# be cleanly reverted if the re-solve fails.
	fixed_vars = JuMP.VariableRef[]
	prior_lower_bounds = Dict{JuMP.VariableRef, Union{Nothing, Float64}}()
	for var in all_variables(planning_problem)
		var_name = name(var)
		if haskey(planning_variable_values, var_name)
			prior_lower_bounds[var] = has_lower_bound(var) ? lower_bound(var) : nothing
			fix(var, planning_variable_values[var_name], force = true)
			push!(fixed_vars, var)
		end
	end

	optimize!(planning_problem)

	if has_values(planning_problem)
		return true
	end

	# Realignment failed: revert the fixings and recover the unfixed solution so that
	# downstream output writing still has a valid (if not incumbent-aligned) solution.
	@warn "update_with_planning_solution!: fixed re-solve returned no primal solution " *
		  "(status: $(termination_status(planning_problem))). Reverting fixings and " *
		  "re-solving unfixed; capacity/dual outputs will reflect the last master solve."
	for var in fixed_vars
		unfix(var)
		lb = prior_lower_bounds[var]
		isnothing(lb) || set_lower_bound(var, lb)
	end
	optimize!(planning_problem)
	return false
end