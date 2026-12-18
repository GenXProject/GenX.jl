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
            # Constrain maximum possible flow for lines eligible for expansion regardless of previous expansions
            @constraint(EP,
                cMaxFlowPossible[l in EXPANSION_LINES],
                eAvail_Trans_Cap[l]<=inputs["pTrans_Max_Possible"][l])
        end
        # Constrain maximum single-stage line capacity reinforcement for lines eligible for expansion
        @constraint(EP,
            cMaxLineReinforcement[l in EXPANSION_LINES],
            vNEW_TRANS_CAP[l]<=inputs["pMax_Line_Reinforcement"][l])
    end
    #END network expansion contraints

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
build order: line $g_i$ may only be built if line $g_{i-1}$ is.
```math
\begin{aligned}
    x_{g_{i-1}} \geq x_{g_{i}} \quad \forall i \geq 2
\end{aligned}
```
Only groups of more than one identical candidate line (`DISCRETE_BUILD_LINE_GROUPS`) are
affected. This is a planning constraint and so must be added to the model that owns the build
decisions: the monolithic model, or the Benders planning problem (never a Benders subproblem,
where `vNEW_TRANS_LINES` is a parameter fixed by the master).
"""
function discrete_build_symmetry!(EP::Model, inputs::Dict)
    haskey(inputs, "DISCRETE_BUILD_LINE_GROUPS") || return
    for g in inputs["DISCRETE_BUILD_LINE_GROUPS"], i in 2:length(g)
        @constraint(EP, EP[:vNEW_TRANS_LINES][g[i - 1]] >= EP[:vNEW_TRANS_LINES][g[i]])
    end
end
