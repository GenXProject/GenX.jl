@doc raw"""
    investment_transmission!(EP::Model, inputs::Dict, setup::Dict)
This function model transmission expansion and adds transmission reinforcement or construction costs to the objective function. Transmission reinforcement costs are equal to the sum across all lines of the product between the transmission reinforcement/construction cost, $\pi^{TCAP}_{l}$, times the additional transmission capacity variable, $\bigtriangleup\varphi^{cap}_{l}$.
```math
\begin{aligned}
    & \sum_{l \in \mathcal{L}}\left(\pi^{TCAP}_{l} \times \bigtriangleup\varphi^{cap}_{l}\right)
\end{aligned}
```
Note that fixed O\&M and replacement capital costs (depreciation) for existing transmission capacity is treated as a sunk cost and not included explicitly in the GenX objective function.

**Accounting for Transmission Between Zones**

Available transmission capacity between zones is set equal to the existing line's maximum power transfer capacity, $\overline{\varphi^{cap}_{l}}$, plus any transmission capacity added on that line (for lines eligible for expansion in the set $\mathcal{E}$). 
```math
\begin{aligned}
    &\varphi^{cap}_{l} = \overline{\varphi^{cap}_{l}} , &\quad \forall l \in (\mathcal{L} \setminus \mathcal{E} ),\forall t  \in \mathcal{T}\\
    % trasmission expansion
    &\varphi^{cap}_{l} = \overline{\varphi^{cap}_{l}} + \bigtriangleup\varphi^{cap}_{l} , &\quad \forall l \in \mathcal{E},\forall t  \in \mathcal{T}        
\end{aligned}
```
The additional transmission capacity, $\bigtriangleup\varphi^{cap}_{l} $, is constrained by a maximum allowed reinforcement, $\overline{\bigtriangleup\varphi^{cap}_{l}}$, for each line $l \in \mathcal{E}$.
```math
\begin{aligned}
    & \bigtriangleup\varphi^{cap}_{l}  \leq \overline{\bigtriangleup\varphi^{cap}_{l}}, &\quad \forall l \in \mathcal{E}
\end{aligned}
```

**Multi-stage runs**

In a multi-stage run the existing capacity $\overline{\varphi^{cap}_{l}}$ is what the previous stage
ended with, and the total capacity of each expandable corridor $c$ is capped by its
`Line_Max_Flow_Possible_MW`, $\overline{\varphi^{cap,max}_{c}}$. A corridor with discrete builds
is split into several lines $\mathcal{L}_c$ (its existing line, if any, and one line per candidate,
see [`expand_discrete_build_lines`](@ref)); any other corridor is a single line.
```math
\begin{aligned}
    & \sum_{l \in \mathcal{L}_c} \varphi^{cap}_{l} \leq \overline{\varphi^{cap,max}_{c}} &\quad \forall c
\end{aligned}
```
The candidate lines $\mathcal{B}_c$ of a discrete corridor are the candidates of every stage. A
line built in an earlier stage stays in service and cannot be built again,
$u_{l} = \overline{\varphi^{cap}_{l}} / \overline{F}_{l} + x_{l} \leq 1$ (see
[`discrete_line_online!`](@ref)), and the lines built in one stage add at most the corridor's
`Line_Max_Stage_Reinforcement_MW`, $\overline{\bigtriangleup\varphi^{cap}_{c}}$:
```math
\begin{aligned}
    & \sum_{l \in \mathcal{B}_c} x_{l} \, \overline{F}_{l} \leq \overline{\bigtriangleup\varphi^{cap}_{c}} &\quad \forall c
\end{aligned}
```
"""
function investment_transmission!(EP::Model, inputs::Dict, setup::Dict)
    println("Investment Transmission Module")

    L = inputs["L"]     # Number of transmission lines
    NetworkExpansion = setup["NetworkExpansion"]
    MultiStage = setup["MultiStage"]
    DiscreteInvestments = setup["DiscreteInvestments"]

    if NetworkExpansion == 1
        # Network lines and zones that are expandable have non-negative maximum reinforcement inputs
        EXPANSION_LINES = inputs["EXPANSION_LINES"]
        if setup["DiscreteInvestments"] == 1
            DISCRETE_BUILD_LINES = inputs["DISCRETE_BUILD_LINES"]
        end
    end

    ### Variables ###

    if MultiStage == 1
        @variable(EP, vTRANSMAX[l = 1:L]>=0)
    end

    if NetworkExpansion == 1
        # Transmission network capacity reinforcements per line
        @variable(EP, vNEW_TRANS_CAP[l in EXPANSION_LINES]>=0)
        if DiscreteInvestments == 1
            @variable(EP, vNEW_TRANS_LINES[l in DISCRETE_BUILD_LINES], Bin)
        end
    end

    ### Expressions ###

    if MultiStage == 1
        @expression(EP, eTransMax[l = 1:L], vTRANSMAX[l])
    else
        @expression(EP, eTransMax[l = 1:L], inputs["pTrans_Max"][l])
    end

    ## Transmission power flow and loss related expressions:
    # Total availabile maximum transmission capacity is the sum of existing maximum transmission capacity plus new transmission capacity
    if NetworkExpansion == 1
        # Continuous-expansion lines (EXPANSION_LINES) add a continuous reinforcement variable;
        # discrete-build lines (DISCRETE_BUILD_LINES, disjoint from EXPANSION_LINES) instead
        # add a binary build variable times the discrete line size. Folding the binary term into the
        # expression keeps eAvail_Trans_Cap an affine expression for those lines (a bare eTransMax[l]
        # would be a Float64, which add_to_expression! cannot mutate).
        @expression(EP, eAvail_Trans_Cap[l = 1:L],
            if l in EXPANSION_LINES
                eTransMax[l] + vNEW_TRANS_CAP[l]
            elseif DiscreteInvestments == 1 && l in DISCRETE_BUILD_LINES
                eTransMax[l] +
                vNEW_TRANS_LINES[l] * inputs["Line_Reinforcement_Cap_Size"][l]
            else
                eTransMax[l]
            end)
    else
        @expression(EP, eAvail_Trans_Cap[l = 1:L], eTransMax[l])
    end
    add_reverse_trans_capacity!(EP, inputs)

    if NetworkExpansion == 1 && DiscreteInvestments == 1
        discrete_line_online!(EP, inputs)
    end

    ## Objective Function Expressions ##

    if NetworkExpansion == 1
        @expression(EP,
            eTotalCNetworkExp,
            sum(vNEW_TRANS_CAP[l] * inputs["pC_Line_Reinforcement"][l]
            for l in EXPANSION_LINES))

        if DiscreteInvestments == 1
            for l in DISCRETE_BUILD_LINES
                add_to_expression!(eTotalCNetworkExp, vNEW_TRANS_LINES[l] * inputs["Line_Reinforcement_Cap_Size"][l] * inputs["pC_Line_Reinforcement"][l])
            end
        end

        if MultiStage == 1
            # OPEX multiplier to count multiple years between two model stages
            # We divide by OPEXMULT since we are going to multiply the entire objective function by this term later,
            # and we have already accounted for multiple years between stages for fixed costs.
            add_to_expression!(EP[:eObj], (1 / inputs["OPEXMULT"]), eTotalCNetworkExp)
        else
            add_to_expression!(EP[:eObj], eTotalCNetworkExp)
        end
    end

    ## End Objective Function Expressions ##

    ### Constraints ###

    if MultiStage == 1
        # Linking constraint for existing transmission capacity
        @constraint(EP, cExistingTransCap[l = 1:L], vTRANSMAX[l]==inputs["pTrans_Max"][l])
    end

    # If network expansion is used:
    if NetworkExpansion == 1
        # Transmission network related power flow and capacity constraints
        if MultiStage == 1
            # Constrain the total capacity of each expandable corridor, built in this or any earlier
            # stage, to its Line_Max_Flow_Possible_MW. A corridor with discrete builds is split
            # into several lines (LINE_MAP_ORIGINAL), whose capacities are summed; any other
            # corridor is a single line.
            rows = corridor_lines(inputs)
            built_lines = DiscreteInvestments == 1 ?
                          union(EXPANSION_LINES, DISCRETE_BUILD_LINES) : EXPANSION_LINES
            EXPANSION_CORRIDORS = sort([c for (c, ls) in rows if any(in(built_lines), ls)])
            @constraint(EP,
                cMaxFlowPossible[c in EXPANSION_CORRIDORS],
                sum(eAvail_Trans_Cap[l] for l in rows[c])<=
                inputs["pTrans_Max_Possible"][first(rows[c])])

            if DiscreteInvestments == 1 && !isempty(DISCRETE_BUILD_LINES)
                # The candidate lines of a discrete corridor serve every stage: one built in an
                # earlier stage is existing capacity now (eTransMax), and cannot be built again.
                @constraint(EP,
                    cDiscreteBuildOnce[l in DISCRETE_BUILD_LINES],
                    EP[:eTransLineOnline][l]<=1)
                # Each stage builds at most Line_Max_Stage_Reinforcement_MW on a discrete corridor.
                candidates = Dict(c => intersect(rows[c], DISCRETE_BUILD_LINES)
                for c in EXPANSION_CORRIDORS)
                DISCRETE_CORRIDORS = [c for c in EXPANSION_CORRIDORS if !isempty(candidates[c])]
                @constraint(EP,
                    cMaxStageDiscreteBuild[c in DISCRETE_CORRIDORS],
                    sum(vNEW_TRANS_LINES[l] * inputs["Line_Reinforcement_Cap_Size"][l]
                    for l in candidates[c])<=
                    inputs["pMax_Corridor_Stage_Reinforcement"][c])
            end
        end
        # Constrain maximum single-stage line capacity reinforcement for lines eligible for expansion
        @constraint(EP,
            cMaxLineReinforcement[l in EXPANSION_LINES],
            vNEW_TRANS_CAP[l]<=inputs["pMax_Line_Reinforcement"][l])
    end
    #END network expansion contraints

end

@doc raw"""
    corridor_lines(inputs::Dict)

The lines of each corridor of `Network.csv`, as a `Dict` from the corridor's line index in
`Network.csv` to the model's line indices. A corridor with discrete builds is split into several
lines (`LINE_MAP_ORIGINAL`, see [`expand_discrete_build_lines`](@ref)); any other corridor is one
line.
"""
function corridor_lines(inputs::Dict)
    L = inputs["L"]
    line_map = get(inputs, "LINE_MAP_ORIGINAL", Dict(l => l for l in 1:L))
    rows = Dict{Int, Vector{Int}}()
    for l in 1:L
        push!(get!(rows, line_map[l], Int[]), l)
    end
    return rows
end

@doc raw"""
    discrete_line_online!(EP::Model, inputs::Dict)

Add the expression `eTransLineOnline[l]`, whether the discrete candidate line `l` is in service:
```math
\begin{aligned}
    u_{l} = \frac{\overline{\varphi^{cap}_{l}}}{\overline{F}_{l}} + x_{l} \quad \forall l \in \mathcal{B}
\end{aligned}
```
where ``\overline{\varphi^{cap}_{l}}`` is the line's existing capacity (`eTransMax`),
``\overline{F}_{l}`` its size (`Line_Reinforcement_Cap_Size`) and ``x_{l}`` its build decision in
this stage (`vNEW_TRANS_LINES`). In a single-stage run a candidate line has no existing capacity, so
``u_{l} = x_{l}``. In a multi-stage run its existing capacity is what earlier stages built, so a line
built in an earlier stage stays in service; `cDiscreteBuildOnce` keeps ``u_{l} \leq 1``. The DC-OPF
constraints of a candidate line and the build order of identical candidates use ``u_{l}``.
"""
function discrete_line_online!(EP::Model, inputs::Dict)
    DISCRETE_BUILD_LINES = inputs["DISCRETE_BUILD_LINES"]
    @expression(EP, eTransLineOnline[l in DISCRETE_BUILD_LINES],
        EP[:eTransMax][l] / inputs["Line_Reinforcement_Cap_Size"][l] +
        EP[:vNEW_TRANS_LINES][l])
end

@doc raw"""
    add_reverse_trans_capacity!(EP::Model, inputs::Dict)

Create `eAvail_Trans_Cap_Reverse`, the available transmission capacity of each line in the
reverse direction (from `End_Zone` to `Start_Zone`). `eAvail_Trans_Cap` is the capacity in the
forward direction.

Transmission expansion adds the same capacity in both directions, so the reverse capacity is the
forward capacity plus a fixed offset, $\delta_{l}$ (`pTrans_Reverse_Offset`), equal to
`Line_Max_Flow_Reverse_MW` minus `Line_Max_Flow_MW`:
```math
\begin{aligned}
    &\varphi^{cap,rev}_{l} = \varphi^{cap}_{l} + \delta_{l}, &\quad \forall l \in \mathcal{L}
\end{aligned}
```
The offset is zero for lines with the same capacity in both directions.
"""
function add_reverse_trans_capacity!(EP::Model, inputs::Dict)
    L = inputs["L"]
    offset = get(inputs, "pTrans_Reverse_Offset", zeros(L))
    @expression(EP, eAvail_Trans_Cap_Reverse[l = 1:L], EP[:eAvail_Trans_Cap][l]+offset[l])
end

@doc raw"""
    discrete_build_symmetry!(EP::Model, inputs::Dict)

Break the symmetry between identical parallel candidate lines on a corridor by imposing a
build order: line $g_i$ may only be in service if line $g_{i-1}$ is.
```math
\begin{aligned}
    u_{g_{i-1}} \geq u_{g_{i}} \quad \forall i \geq 2
\end{aligned}
```
``u_{l}`` is `eTransLineOnline` (see [`discrete_line_online!`](@ref)): the build decision in a
single-stage run, and also counting the lines built in earlier stages in a multi-stage run, where
ordering the builds of one stage alone would forbid building the next line of a corridor once an
earlier stage had built its first.
Only groups of more than one identical candidate line (`DISCRETE_BUILD_LINE_GROUPS`) are
affected. This is a planning constraint and so must be added to the model that owns the build
decisions: the monolithic model, or the Benders planning problem (never a Benders subproblem,
where `vNEW_TRANS_LINES` is a parameter fixed by the master).
"""
function discrete_build_symmetry!(EP::Model, inputs::Dict)
    haskey(inputs, "DISCRETE_BUILD_LINE_GROUPS") || return
    for g in inputs["DISCRETE_BUILD_LINE_GROUPS"], i in 2:length(g)
        @constraint(EP, EP[:eTransLineOnline][g[i - 1]] >= EP[:eTransLineOnline][g[i]])
    end
end
