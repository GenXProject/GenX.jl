@doc raw"""
	write_planning_problem_costs(path, inputs, setup, benders_results, planning_problem, benders_bundle=nothing)

Write the Benders cost breakdown to `planning_problem_costs.csv`. Its rows are named as in
`costs.csv` (see [`COST_ROW_NAMES`](@ref)); the internal codes are given in brackets below.

First-stage (planning) costs — `Fixed costs` (`cFix`), `Network expansion costs`
(`cNetworkExp`) and `Unmet planning policy penalty` (`cUnmetPlanningPolicyPenalty`) — are
evaluated against the best Benders planning solution stored in `benders_results.planning_sol`
(no re-solve required, so they are valid even when the master model holds no solver values).
Fixed costs come from [`fixed_cost_breakdown`](@ref), as in `costs.csv`, and are also split
into `Investment costs` (`cInv`) and `Fixed O&M costs` (`cFom`), which add up to
`Fixed costs`.

When `benders_bundle` is supplied, the operational (second-stage) costs aggregated from the
solved subproblems are added as additional rows, mirroring the monolithic `write_costs`:
`Variable O&M costs` (`cVar`), `Fuel costs` (`cFuel`), `Non-served energy costs` (`cNSE`) and
`Start-up costs` (`cStart`, non-fuel startup O&M plus startup fuel), and, with `Markets = 1`,
`Market purchase costs` (`cMarketPurchase`) and `Market sales revenue` (`cMarketSales`,
negative). In that case `Total cost` (`cTotal`) is the actual cost of the incumbent design
(fixed + network + operational), which equals the Benders upper bound. When `benders_bundle`
is `nothing` (e.g. the no-values early-return path) only the first-stage rows are written and
`Total cost` is taken from the master objective `value(eObj)`.

Per-zone columns (`Zone1 … ZoneZ`) are appended when multiple zones exist. Fixed costs are
always broken out by zone; with a bundle the operational costs are too (matching the monolithic
per-zone layout). System-wide rows without a per-resource attribution — network expansion and
the unmet planning policy penalty — are written as empty cells in each zone column.
"""
function write_planning_problem_costs(path::AbstractString, inputs::Dict, setup::Dict, benders_results::NamedTuple, planning_problem::Model, benders_bundle=nothing)
    gen = inputs["RESOURCES"]
    Z = inputs["Z"]

    # Build a value-lookup function from the best Benders planning solution.
    # JuMP's value(f, expr) evaluates a linear expression by calling f on each
    # variable — no re-solve of the model is needed.
    planning_sol = benders_results.planning_sol
    var_vals = planning_sol.values  # Dict{String, Float64}
    val_fn = var -> get(var_vals, name(var), 0.0)
    EP = planning_problem

    scale2 = setup["ParameterScale"] == 1 ? ModelScalingFactor^2 : 1.0

    # ---- First-stage (planning) costs, evaluated at the incumbent planning solution ----
    # Fixed costs per resource, the same attribution costs.csv uses: every resource's eCFix,
    # storage energy and charge capacity, each co-located VRE+storage component and Allam.
    fixed = fixed_cost_breakdown(EP, inputs, setup; val = x -> value(val_fn, x))
    cFix = sum(fixed.fix; init = 0.0)
    cFom = sum(fixed.fix_fom; init = 0.0)
    cInv = cFix - cFom

    cNetworkExp = (setup["NetworkExpansion"] == 1 && Z > 1 && haskey(EP.obj_dict, :eTotalCNetworkExp)) ?
                  value(val_fn, EP[:eTotalCNetworkExp]) : 0.0

    cUnmetPolicy = 0.0
    if haskey(inputs, "MinCapPriceCap") && haskey(EP.obj_dict, :eTotalCMinCapSlack)
        cUnmetPolicy += value(val_fn, EP[:eTotalCMinCapSlack])
    end
    if haskey(inputs, "MaxCapPriceCap") && haskey(EP.obj_dict, :eTotalCMaxCapSlack)
        cUnmetPolicy += value(val_fn, EP[:eTotalCMaxCapSlack])
    end

    # Per-zone fixed cost from the incumbent planning solution (raw model units).
    zone_sum(v, z) = sum(v[resources_in_zone_by_rid(gen, z)]; init = 0.0)
    cfix_zone = [zone_sum(fixed.fix, z) for z in 1:Z]
    cfom_zone = [zone_sum(fixed.fix_fom, z) for z in 1:Z]
    cinv_zone = cfix_zone .- cfom_zone

    if benders_bundle === nothing
        # No operational bundle available (e.g. master has no solver values): first-stage costs
        # only. cTotal comes from the master objective, which folds operational cost into vTHETA.
        cost_list = ["cTotal", "cFix", "cNetworkExp", "cUnmetPlanningPolicyPenalty", "cInv", "cFom"]
        cTotal = value(val_fn, EP[:eObj])
        total_cost = [cTotal, cFix, cNetworkExp, cUnmetPolicy, cInv, cFom] .* scale2
        dfCost = DataFrame(Costs = cost_row_name.(cost_list), Total = total_cost)
        for z in 1:Z
            # `missing` writes an empty cell, keeping the column numeric when
            # read back; a string placeholder makes the whole column text.
            dfCost[!, Symbol("Zone$z")] = [missing, cfix_zone[z] * scale2,
                missing, missing, cinv_zone[z] * scale2, cfom_zone[z] * scale2]
        end
        write_table(path, "planning_problem_costs", dfCost)
        return nothing
    end

    # ---- Operational (second-stage) costs, aggregated per zone from the subproblems ----
    # Fuel is aggregated to zones here from the per-plant vectors; startup fuel is folded into
    # cStart (matching the monolithic decomposition). Non-fuel startup O&M is in start_om_cost_zone.
    cvar_zone = collect(benders_bundle.var_om_cost_zone)
    cnse_zone = collect(benders_bundle.nse_cost_zone)
    cfuel_zone = zeros(Z)
    cstart_zone = zeros(Z)
    for z in 1:Z
        Y_ZONE = resources_in_zone_by_rid(gen, z)
        cfuel_zone[z] = sum(benders_bundle.fuel_cost_out[Y_ZONE]; init = 0.0)
        cstart_zone[z] = benders_bundle.start_om_cost_zone[z] + sum(benders_bundle.fuel_cost_start[Y_ZONE]; init = 0.0)
    end
    # Market purchases and sales (zero without markets); sales are negative, as in the objective
    cmkt_buy_zone = collect(benders_bundle.market_buy_cost_zone)
    cmkt_sell_zone = collect(benders_bundle.market_sell_cost_zone)
    ctotal_zone = cfix_zone .+ cvar_zone .+ cfuel_zone .+ cnse_zone .+ cstart_zone .+
                  cmkt_buy_zone .+ cmkt_sell_zone

    # System-wide operational totals (sum over zones so the columns reconcile with Total).
    cVar = sum(cvar_zone)
    cFuel = sum(cfuel_zone)
    cNSE = sum(cnse_zone)
    cStart = sum(cstart_zone)
    cMarketPurchase = sum(cmkt_buy_zone)
    cMarketSales = sum(cmkt_sell_zone)

    # Actual total cost of the incumbent design = fixed + network + operational. This equals the
    # Benders upper bound; it differs from the master objective value(eObj), which uses the
    # vTHETA lower-bound approximation of operational cost.
    cTotal = cFix + cVar + cFuel + cNSE + cStart + cNetworkExp + cUnmetPolicy +
             cMarketPurchase + cMarketSales

    # cInv and cFom split cFix, so they are not part of cTotal.
    cost_list = ["cTotal", "cFix", "cVar", "cFuel", "cNSE", "cStart", "cNetworkExp",
        "cUnmetPlanningPolicyPenalty", "cInv", "cFom"]
    total_cost = [cTotal, cFix, cVar, cFuel, cNSE, cStart, cNetworkExp, cUnmetPolicy,
        cInv, cFom] .* scale2
    has_markets = setup["Markets"] == 1
    if has_markets
        append!(cost_list, ["cMarketPurchase", "cMarketSales"])
        append!(total_cost, [cMarketPurchase, cMarketSales] .* scale2)
    end
    dfCost = DataFrame(Costs = cost_row_name.(cost_list), Total = total_cost)

    for z in 1:Z
        col = Union{Missing, Float64}[
            ctotal_zone[z] * scale2,
            cfix_zone[z] * scale2,
            cvar_zone[z] * scale2,
            cfuel_zone[z] * scale2,
            cnse_zone[z] * scale2,
            cstart_zone[z] * scale2,
            missing,
            missing,
            cinv_zone[z] * scale2,
            cfom_zone[z] * scale2,
        ]
        has_markets && append!(col, [cmkt_buy_zone[z] * scale2, cmkt_sell_zone[z] * scale2])
        dfCost[!, Symbol("Zone$z")] = col
    end

    write_table(path, "planning_problem_costs", dfCost)
    return nothing
end
