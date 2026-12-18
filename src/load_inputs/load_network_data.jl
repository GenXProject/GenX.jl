@doc raw"""
    load_network_data!(setup::Dict, path::AbstractString, inputs_nw::Dict)

Function for reading input parameters related to the electricity transmission network
"""
function load_network_data!(setup::Dict, path::AbstractString, inputs_nw::Dict)
    scale_factor = setup["ParameterScale"] == 1 ? ModelScalingFactor : 1

    filename = "Network.csv"
    network_var = load_dataframe(joinpath(path, filename))
    # Line_Max_Reinforcement_MW is the deprecated name of Line_Max_Stage_Reinforcement_MW.
    # The column is read only when NetworkExpansion = 1.
    rename_deprecated_column!(network_var, filename,
        :Line_Max_Stage_Reinforcement_MW, :Line_Max_Reinforcement_MW;
        required = setup["NetworkExpansion"] == 1)

    setup["NetworkExpansion"] == 1 && warn_one_way_expandable_lines(network_var)

    # If there are any discrete-build lines, rebuild the network_var dataframe so that each
    # discrete new line becomes its own row (with its own flow variable downstream). Everything
    # below derives per-line inputs positionally from network_var, so this expansion propagates
    # to the whole model with no further changes required here.
    # With NetworkExpansion = 0 nothing can be built, so Discrete_Build is ignored and each
    # corridor stays one fixed row. Splitting it would add 0 MW rows that nothing marks as
    # buildable; under DC-OPF those pin the corridor's angle difference to zero.
    has_discrete_lines = setup["DiscreteInvestments"] == 1 &&
                         "Discrete_Build" in names(network_var) &&
                         any(skipmissing(network_var.Discrete_Build) .== 1)
    if setup["NetworkExpansion"] == 1 && has_discrete_lines
        multi_stage = setup["MultiStage"] == 1
        # Each discrete-build corridor's per-stage reinforcement limit, read before the split
        # overwrites the column. In a multi-stage run the split rows of a corridor are its candidate
        # lines for every stage, so this limit is imposed on the corridor's builds in each stage.
        line_rows = findall(!ismissing, network_var[!, :Network_Lines])
        stage_reinforcement = [coalesce(network_var[r, :Line_Max_Stage_Reinforcement_MW], 0)
                               for r in line_rows]
        inputs_nw["pMax_Corridor_Stage_Reinforcement"] = max.(0.0, Float64.(stage_reinforcement)) /
                                                         scale_factor # convert to GW
        # LINE_MAP_ORIGINAL maps each expanded line index => the original CSV line index, so that
        # per-line results (e.g. flows) can be summed back to the user-provided corridors.
        # DISCRETE_BUILD_LINE_GROUPS lists the discrete new-line indices for each corridor with more
        # than one new line, for build-order (symmetry-breaking) constraints.
        network_var, inputs_nw["LINE_MAP_ORIGINAL"], inputs_nw["DISCRETE_BUILD_LINE_GROUPS"] = expand_discrete_build_lines(
            network_var; multi_stage)
    end

    as_vector(col::Symbol) = collect(skipmissing(network_var[!, col]))
    to_floats(col::Symbol) = convert(Array{Float64}, as_vector(col))

    # Number of zones in the network
    Z = length(as_vector(:Network_zones))
    inputs_nw["Z"] = Z
    # Number of lines in the network
    L = length(as_vector(:Network_Lines))
    inputs_nw["L"] = L

    # Topology of the network source-sink matrix
    inputs_nw["pNet_Map"] = load_network_map(network_var, Z, L)

    # Transmission capacity of the network (in MW) in the forward direction (Start_Zone to End_Zone)
    trans_max_mw = to_floats(:Line_Max_Flow_MW)
    # Files with a negative value loaded before this check was added, so warn rather than stop.
    bad_fwd = findall(<(0), trans_max_mw)
    if !isempty(bad_fwd)
        @warn "Network.csv: Line_Max_Flow_MW is negative for lines $(bad_fwd). Line capacities " *
              "should be non-negative."
    end
    inputs_nw["pTrans_Max"] = trans_max_mw / scale_factor  # convert to GW

    # Optional transmission capacity in the reverse direction (End_Zone to Start_Zone). A missing
    # column or blank cell means the line has the same capacity in both directions.
    trans_max_reverse_mw = optional_line_floats(network_var, :Line_Max_Flow_Reverse_MW,
        trans_max_mw)
    # Check only the cells the user filled in, so an error never names a column the user does
    # not have. Blank cells take the forward value, which is checked (with a warning) above.
    rev_given = given_line_values(network_var, :Line_Max_Flow_Reverse_MW)
    bad_rev = findall(l -> rev_given[l] && trans_max_reverse_mw[l] < 0, eachindex(trans_max_mw))
    if !isempty(bad_rev)
        error("Network.csv: Line_Max_Flow_Reverse_MW must be non-negative (lines $(bad_rev)).")
    end
    # Transmission expansion adds the same capacity in both directions, so the reverse capacity
    # of a line is always its forward capacity plus this fixed offset (zero for symmetric lines).
    inputs_nw["pTrans_Reverse_Offset"] = (trans_max_reverse_mw .- trans_max_mw) / scale_factor
    # Lines with different capacities in the two directions
    inputs_nw["ASYMMETRIC_LINES"] = findall(!=(0), inputs_nw["pTrans_Reverse_Offset"])

    if setup["Trans_Loss_Segments"] == 1
        # Line percentage Loss - valid for case when modeling losses as a fixed percent of absolute value of power flows
        inputs_nw["pPercent_Loss"] = to_floats(:Line_Loss_Percentage)
        # Files with values outside [0, 1) loaded before this check was added, so warn rather than
        # stop. A value of 1 or more is most likely a percentage entered instead of a fraction.
        bad_fwd_loss = findall(x -> !(0 <= x < 1), inputs_nw["pPercent_Loss"])
        if !isempty(bad_fwd_loss)
            @warn "Network.csv: Line_Loss_Percentage is outside [0, 1) for lines " *
                  "$(bad_fwd_loss). It is a fraction of the flow (0.02 means 2%). Blank " *
                  "Line_Loss_Percentage_Reverse cells use these values too."
        end
        # Optional loss percentage for flows in the reverse direction; defaults to Line_Loss_Percentage
        inputs_nw["pPercent_Loss_Reverse"] = optional_line_floats(network_var,
            :Line_Loss_Percentage_Reverse, inputs_nw["pPercent_Loss"])
        loss_rev_given = given_line_values(network_var, :Line_Loss_Percentage_Reverse)
        bad_loss = findall(l -> loss_rev_given[l] &&
                                    !(0 <= inputs_nw["pPercent_Loss_Reverse"][l] < 1),
            1:L)
        if !isempty(bad_loss)
            error("Network.csv: Line_Loss_Percentage_Reverse must be a fraction in [0, 1) " *
                  "(lines $(bad_loss)).")
        end
    elseif setup["Trans_Loss_Segments"] >= 2
        # Transmission line voltage (in kV)
        inputs_nw["kV"] = to_floats(:Line_Voltage_kV)
        # Transmission line resistance (in Ohms) - Used when modeling quadratic transmission losses
        inputs_nw["Ohms"] = to_floats(:Line_Resistance_Ohms)
        if :Line_Loss_Percentage_Reverse in propertynames(network_var) &&
           any(!ismissing, network_var[!, :Line_Loss_Percentage_Reverse])
            @warn "Network.csv has a Line_Loss_Percentage_Reverse column, but it is only used " *
                  "when Trans_Loss_Segments = 1. Quadratic losses (Trans_Loss_Segments >= 2) use " *
                  "the same resistance in both directions, so this column is ignored."
        end
    end

    ## Inputs for the DC-OPF
    if setup["DC_OPF"] == 1
        if !isempty(inputs_nw["ASYMMETRIC_LINES"])
            @warn "DC_OPF = 1 and lines $(inputs_nw["ASYMMETRIC_LINES"]) have a different " *
                  "Line_Max_Flow_Reverse_MW than Line_Max_Flow_MW. Under DC-OPF, loop flows are " *
                  "already modeled by the flow-angle relationship, so reverse limits should only " *
                  "represent direction-dependent constraints that DC-OPF does not capture (for " *
                  "example stability, voltage or contingency limits). Interface transfer limits " *
                  "computed from a nodal network already include loop-flow effects and would " *
                  "double-count them."
        end
        println("Reading DC-OPF values...")
        # Transmission line voltage (in kV)
        line_voltage_kV = to_floats(:Line_Voltage_kV)
        # Transmission line reactance (in Ohms)
        line_reactance_Ohms = to_floats(:Line_Reactance_Ohms)
        # Line angle limit (in radians)
        inputs_nw["Line_Angle_Limit"] = to_floats(:Angle_Limit_Rad)
        # DC-OPF coefficient for each line (in MW when not scaled, in GW when scaled) 
        # MW = (kV)^2/Ohms 
        inputs_nw["pDC_OPF_coeff"] = ((line_voltage_kV .^ 2) ./ line_reactance_Ohms) /
                                     scale_factor
    end

    # Maximum possible flow after reinforcement for use in linear segments of piecewise approximation
    inputs_nw["pTrans_Max_Possible"] = inputs_nw["pTrans_Max"]

    if setup["NetworkExpansion"] == 1
        # Read between zone network reinforcement costs per peak MW of capacity added
        inputs_nw["pC_Line_Reinforcement"] = to_floats(:Line_Reinforcement_Cost_per_MWyr) /
                                             scale_factor # convert to million $/GW/yr with objective function in millions
        # Maximum reinforcement allowed in MW within one stage (the only stage in a
        # single-stage run). In multi-stage runs, Line_Max_Flow_Possible_MW caps the total.
        #NOTE: values <0 indicate no expansion possible
        inputs_nw["pMax_Line_Reinforcement"] = map(x -> max(0, x),
            to_floats(:Line_Max_Stage_Reinforcement_MW)) / scale_factor # convert to GW
        inputs_nw["pTrans_Max_Possible"] += inputs_nw["pMax_Line_Reinforcement"]
    end
    # Maximum possible flow in the reverse direction (expansion is the same in both directions)
    inputs_nw["pTrans_Max_Possible_Reverse"] = inputs_nw["pTrans_Max_Possible"] .+
                                               inputs_nw["pTrans_Reverse_Offset"]

    # Multi-Stage
    if setup["MultiStage"] == 1 
        # Capital recovery period for transmission expansion. Annuities are
        # discounted at the general discount rate from multi_stage_settings.yml,
        # so a line-specific WACC column has no effect. It is only read, in the
        # first stage, to warn when it would have changed the results. The
        # multi-stage settings are absent when inputs are loaded outside a run.
        if setup["NetworkExpansion"] >= 1
            inputs_nw["Capital_Recovery_Period_Trans"] = to_floats(:Capital_Recovery_Period)
            ms = get(setup, "MultiStageSettingsDict", nothing)
            if ms !== nothing && get(ms, "CurStage", 1) == 1 &&
               haskey(ms, "DiscountRate") && "WACC" in names(network_var)
                warn_ignored_wacc(to_floats(:WACC), ms["DiscountRate"], "Network.csv")
            end
        end

        # Max Flow Possible on Each Line
        inputs_nw["pLine_Max_Flow_Possible_MW"] = to_floats(:Line_Max_Flow_Possible_MW) /
                                                  scale_factor # Convert to GW
    end

    # Transmission line (between zone) loss coefficient (resistance/voltage^2)
    inputs_nw["pTrans_Loss_Coef"] = zeros(Float64, L)
    # Loss coefficient for flows in the reverse direction. Only percentage losses can differ by direction.
    loss_coef_reverse = zeros(Float64, L)
    if setup["Trans_Loss_Segments"] == 1
        inputs_nw["pTrans_Loss_Coef"] = inputs_nw["pPercent_Loss"]
        loss_coef_reverse = inputs_nw["pPercent_Loss_Reverse"]
    elseif setup["Trans_Loss_Segments"] >= 2
        # If zones are connected, loss coefficient is R/V^2 where R is resistance in Ohms and V is voltage in Volts
        inputs_nw["pTrans_Loss_Coef"] = (inputs_nw["Ohms"] / 10^6) ./
                                        (inputs_nw["kV"] / 10^3) .^ 2 * scale_factor # 1/GW ***
        loss_coef_reverse = inputs_nw["pTrans_Loss_Coef"]
    end

    ## Sets and indices for transmission losses and expansion
    inputs_nw["TRANS_LOSS_SEGS"] = setup["Trans_Loss_Segments"] # Number of segments used in piecewise linear approximations quadratic loss functions
    # Lines for which loss coefficients apply (are non-zero in either direction)
    inputs_nw["LOSS_LINES"] = findall((inputs_nw["pTrans_Loss_Coef"] .!= 0) .|
                                      (loss_coef_reverse .!= 0))

    if setup["NetworkExpansion"] == 1
        # Discrete discrete-build lines get their own binary build variable (vNEW_TRANS_LINES), so
        # they must be identified before EXPANSION_LINES and then excluded from it - otherwise they
        # would also receive a continuous vNEW_TRANS_CAP and be double-counted in eAvail_Trans_Cap.
        if setup["DiscreteInvestments"] == 1
            if "Discrete_Build" in names(network_var)
                integer_vals = collect(skipmissing(network_var[!, :Discrete_Build]))
                inputs_nw["DISCRETE_BUILD_LINES"] = findall(x -> x == 1, integer_vals)
            else
                inputs_nw["DISCRETE_BUILD_LINES"] = Int[]
            end

            if "New_Line_Cap_Size_MW" in names(network_var)
                inputs_nw["Line_Reinforcement_Cap_Size"] = to_floats(:New_Line_Cap_Size_MW) / scale_factor # convert to GW
            else
                error("Network.csv is missing the New_Line_Cap_Size_MW column, which is required when DiscreteInvestments = 1.")
            end

            if "BigM" in names(network_var)
                inputs_nw["BigM"] = to_floats(:BigM) / scale_factor # convert to GW
            else
                inputs_nw["BigM"] = inputs_nw["Line_Reinforcement_Cap_Size"] * 10 # default BigM value if not provided
            end
        else
            inputs_nw["DISCRETE_BUILD_LINES"] = Int[]
        end

        # Discrete candidate lines whose corridor hosts no other (non-candidate) line. These are the
        # only lines that can supply their corridor's DC-OPF angle-difference limit, and they do so
        # build-gated. See find_new_corridor_discrete_lines.
        inputs_nw["NEW_CORRIDOR_DISCRETE_LINES"] = find_new_corridor_discrete_lines(
            inputs_nw["pNet_Map"], inputs_nw["DISCRETE_BUILD_LINES"])

        # Network lines eligible for continuous reinforcement have non-negative maximum reinforcement
        # inputs; discrete discrete-build lines are handled separately and excluded here. The raw
        # (unclamped) reinforcement column is used for the eligibility test so that lines flagged with
        # a negative value - including the residual rows of a from-zero discrete-build corridor - are
        # genuinely excluded (pMax_Line_Reinforcement clamps negatives to 0, which would include them).
        inputs_nw["EXPANSION_LINES"] = setdiff(
            findall(to_floats(:Line_Max_Stage_Reinforcement_MW) .>= 0),
            inputs_nw["DISCRETE_BUILD_LINES"])
    end

    println(filename * " Successfully Read!")

    return network_var
end

@doc raw"""
    optional_line_floats(network_var::DataFrame, col::Symbol, default::Vector{Float64})

Per-line values of an optional `Network.csv` column. Where the column is absent or a cell is
blank, the value from `default` is used. This lets a single-direction input (for example
`Line_Max_Flow_MW`) stand in for its reverse-direction counterpart.

Cells are read by line row rather than with `skipmissing`, so a blank cell keeps its position.
"""
function optional_line_floats(network_var::DataFrame, col::Symbol, default::Vector{Float64})
    col in propertynames(network_var) || return copy(default)
    line_rows = findall(!ismissing, network_var[!, :Network_Lines])
    vals = network_var[line_rows, col]
    return [ismissing(v) ? default[i] : Float64(v) for (i, v) in enumerate(vals)]
end

"""
    warn_one_way_expandable_lines(network_var::DataFrame)

Warn about lines that have capacity in only one direction but can be expanded.

Expansion adds the same capacity in both directions, so building on a one-way line (for example
`Line_Max_Flow_Reverse_MW = 0`) also allows flow in the direction that had none. A line counts as
expandable when `Line_Max_Stage_Reinforcement_MW` is positive, which covers both continuous and discrete
builds.
"""
function warn_one_way_expandable_lines(network_var::DataFrame)
    :Line_Max_Flow_Reverse_MW in propertynames(network_var) || return nothing
    :Line_Max_Stage_Reinforcement_MW in propertynames(network_var) || return nothing
    line_rows = findall(!ismissing, network_var[!, :Network_Lines])
    fwd = Float64.(network_var[line_rows, :Line_Max_Flow_MW])
    rev = optional_line_floats(network_var, :Line_Max_Flow_Reverse_MW, fwd)
    reinf = [ismissing(x) ? 0.0 : Float64(x)
             for x in network_var[line_rows, :Line_Max_Stage_Reinforcement_MW]]
    one_way = findall(l -> ((fwd[l] == 0) != (rev[l] == 0)) && reinf[l] > 0,
        eachindex(fwd))
    if !isempty(one_way)
        @warn "Network.csv lines $(one_way) have capacity in only one direction but can be " *
              "expanded. Expansion adds the same capacity in both directions, so any capacity " *
              "built on these lines also allows flow in the direction that has none today. To " *
              "keep a line one-way, set its Line_Max_Stage_Reinforcement_MW to 0 or less."
    end
    return nothing
end

"""
    given_line_values(network_var::DataFrame, col::Symbol)

For each line, whether the optional `Network.csv` column `col` has a value (`false` for every line
when the column is absent).
"""
function given_line_values(network_var::DataFrame, col::Symbol)
    line_rows = findall(!ismissing, network_var[!, :Network_Lines])
    col in propertynames(network_var) || return falses(length(line_rows))
    return .!ismissing.(network_var[line_rows, col])
end

@doc raw"""
    expand_discrete_build_lines(network_var::DataFrame; multi_stage::Bool = false)

Rebuild the transmission network dataframe so that discrete new lines each become their own row.

Returns a tuple `(df, line_map, line_groups)`:
  - `df` is the rebuilt dataframe.
  - `line_map` is a `Dict{Int, Int}` mapping each new (expanded) line index `1:new_L` to the
    original line index it was derived from. Downstream results (e.g. `write_transmission_flows`)
    are written one row per expanded line index, so `line_map` lets those results be summed back to
    the original user-provided corridors. It is the dictionary form of the `Original_Line_Index`
    column.
  - `line_groups` is a `Vector{Vector{Int}}` listing the discrete new-line indices for each corridor
    that produced more than one new line (e.g. `[[10, 11, 12, 13]]`). Used later to impose a
    build-order constraint on identical parallel lines to remove degenerate (symmetric) solutions.

For every line with `Discrete_Build == 1`, the number of discrete new lines is
`floor(Line_Max_Stage_Reinforcement_MW / New_Line_Cap_Size_MW)`, treating `Line_Max_Stage_Reinforcement_MW` as
the *additional* capacity allowed on top of the existing `Line_Max_Flow_MW`.

In a multi-stage run (`multi_stage = true`) the new lines are instead the candidates of every stage:
a line built in one stage is existing capacity in the next, where it cannot be built again. Their
number is then `floor((Line_Max_Flow_Possible_MW - Line_Max_Flow_MW) / New_Line_Cap_Size_MW)`, the
most that can ever be built on the corridor, and the per-stage limit
`Line_Max_Stage_Reinforcement_MW` is imposed on the corridor's builds in each stage by
[`investment_transmission!`](@ref).

Each new line is a copy of the original line's row except:
  - `Line_Max_Flow_MW` is set to 0 (no pre-existing capacity),
  - `Line_Max_Stage_Reinforcement_MW` is set to `New_Line_Cap_Size_MW` (its own discrete size),
  - `Discrete_Build` stays 1 (marking it as a discrete buildable line).

The residual "existing" line row keeps its `Line_Max_Flow_MW`, has `Discrete_Build` reset to 0, and
has `Line_Max_Stage_Reinforcement_MW` set negative so it is excluded from continuous expansion (all new
capacity comes from the discrete lines instead).

A discrete-build corridor with **no existing capacity** (`Line_Max_Flow_MW` is 0, and so is
`Line_Max_Flow_Reverse_MW` if given) is the exception: it emits no residual row at all, only its
discrete new lines. A zero-capacity, non-expandable residual row would otherwise impose the exact
DC-OPF flow-angle coupling on a line that does not exist, pinning the corridor's angle difference to zero and preventing any candidate line built there
from carrying power. The row is still emitted when the corridor produces no discrete new lines, so
that every original corridor keeps at least one row and none disappears from the outputs.

An `Original_Line_Index` column is added so the corridor a row belongs to can be recovered later.

The dataframe mixes zone-indexed columns (the leading label column and `Network_zones`, length Z)
with line-indexed columns (length L); only the line rows are expanded, leaving each zone column's
`skipmissing` sequence unchanged.
"""
function expand_discrete_build_lines(network_var::DataFrame; multi_stage::Bool = false)
    cols = names(network_var)

    # Line-indexed rows are those with a non-missing Network_Lines entry.
    line_rows = findall(!ismissing, network_var[!, :Network_Lines])
    L_orig = length(line_rows)

    # The leading (label) column and Network_zones are zone-indexed; everything else is
    # line-indexed and gets expanded.
    zone_cols = Set{String}([cols[1], "Network_zones"])
    line_cols = [c for c in cols if !(c in zone_cols)]

    # Per-line values (indexed 1:L_orig) for the columns that drive the split.
    lineval(col) = [network_var[r, col] for r in line_rows]
    ib_vals = lineval(:Discrete_Build)
    reinf_vals = lineval(:Line_Max_Stage_Reinforcement_MW)
    if multi_stage
        "Line_Max_Flow_Possible_MW" in cols ||
            error("Network.csv is missing the Line_Max_Flow_Possible_MW column, which is " *
                  "required in multi-stage runs.")
        possible_vals = lineval(:Line_Max_Flow_Possible_MW)
    end
    flow_vals = lineval(:Line_Max_Flow_MW)
    rev_flow_vals = :Line_Max_Flow_Reverse_MW in propertynames(network_var) ?
                    lineval(:Line_Max_Flow_Reverse_MW) : fill(missing, L_orig)
    size_vals = "New_Line_Cap_Size_MW" in cols ? lineval(:New_Line_Cap_Size_MW) :
                fill(missing, L_orig)

    is_discrete_build(p) = !ismissing(ib_vals[p]) && ib_vals[p] == 1
    # Existing capacity in either direction. A line with only reverse capacity still has an
    # existing row, which keeps that capacity.
    has_existing_capacity(p) = (!ismissing(flow_vals[p]) && flow_vals[p] != 0) ||
                               (!ismissing(rev_flow_vals[p]) && rev_flow_vals[p] != 0)

    # Build the expanded ordering as (source_line, role) pairs, with the existing line immediately
    # followed by its discrete new lines.
    order = Tuple{Int, Symbol}[]
    for p in 1:L_orig
        n_new = 0
        if is_discrete_build(p)
            sz = size_vals[p]
            if ismissing(sz) || sz <= 0
                error("Network line $(p) has Discrete_Build = 1 but a missing or non-positive " *
                      "New_Line_Cap_Size_MW. A positive discrete line size is required.")
            end
            # Line_Max_Stage_Reinforcement_MW is the additional capacity allowed on top of the existing
            # Line_Max_Flow_MW, so the number of discrete new lines is that amount divided by the
            # size. In a multi-stage run the new lines serve every stage, so their number is set by
            # the most that can be added over all stages, Line_Max_Flow_Possible_MW minus the
            # existing capacity.
            additional_mw = multi_stage ?
                            coalesce(possible_vals[p], 0) - coalesce(flow_vals[p], 0) :
                            reinf_vals[p]
            n_new = additional_mw <= 0 ? 0 : floor(Int, additional_mw / sz)
            if n_new > 0 && !isapprox(n_new * sz, additional_mw)
                @warn "Network line $(p): additional capacity ($(additional_mw) MW) is not " *
                      "an integer multiple of New_Line_Cap_Size_MW ($(sz) MW); building " *
                      "$(n_new) discrete line(s) totaling $(n_new * sz) MW."
            end
        end

        # A discrete-build corridor with no existing capacity emits no residual "existing" row. Such
        # a row would be a zero-capacity, non-expandable line, and under DC-OPF that is not
        # harmless: its flow is forced to zero, the exact flow-angle coupling then pins the
        # corridor's angle difference to zero, and - because every parallel row on a corridor shares
        # that angle difference - no candidate line built there could carry any power. Dropping it
        # also leaves the corridor with no always-on angle limit, which is what allows the candidate
        # lines to supply a build-gated one instead (see find_new_corridor_discrete_lines).
        # Keep the row when n_new == 0 so a corridor never disappears from the model or the outputs.
        new_corridor = is_discrete_build(p) && !has_existing_capacity(p) && n_new > 0
        new_corridor || push!(order, (p, :existing))
        for _ in 1:n_new
            push!(order, (p, :new))
        end
    end
    new_L = length(order)

    # Rebuild each line column by copying the source line's value for every emitted row.
    new_line_data = Dict{String, Vector}()
    for c in line_cols
        src = [network_var[r, c] for r in line_rows]
        new_line_data[c] = [src[p] for (p, _) in order]
    end
    orig_index = [p for (p, _) in order]

    # A new discrete line is a new circuit with the same capacity in both directions, so it must
    # not inherit the corridor's reverse capacity. Widen the column type so it can hold a 0.
    has_reverse = "Line_Max_Flow_Reverse_MW" in line_cols
    if has_reverse
        new_line_data["Line_Max_Flow_Reverse_MW"] = Vector{Union{Missing, Float64}}(
            new_line_data["Line_Max_Flow_Reverse_MW"])
    end

    # Per-role overrides.
    for (i, (p, role)) in enumerate(order)
        if role == :new
            new_line_data["Line_Max_Flow_MW"][i] = 0
            has_reverse && (new_line_data["Line_Max_Flow_Reverse_MW"][i] = 0)
            new_line_data["Line_Max_Stage_Reinforcement_MW"][i] = size_vals[p]
            new_line_data["Discrete_Build"][i] = 1
        elseif is_discrete_build(p) # residual existing line of an discrete-build corridor
            new_line_data["Discrete_Build"][i] = 0
            # Disable continuous expansion on the existing line; all new capacity now comes from
            # the discrete lines (excluded from EXPANSION_LINES since reinforcement < 0).
            new_line_data["Line_Max_Stage_Reinforcement_MW"][i] = -1
        end
    end
    # Renumber Network_Lines sequentially so the values stay 1..new_L.
    new_line_data["Network_Lines"] = collect(1:new_L)

    # Assemble the rebuilt dataframe. Line columns occupy the first new_L rows; zone columns keep
    # their original values. Pad the shorter dimension with missing.
    Z = length(collect(skipmissing(network_var[!, :Network_zones])))
    nrows = max(new_L, Z)
    pad(v) = vcat(v, fill(missing, nrows - length(v)))

    df = DataFrame()
    for c in cols
        df[!, c] = c in zone_cols ? pad(collect(network_var[!, c])) : pad(new_line_data[c])
    end
    df[!, :Original_Line_Index] = pad(orig_index)

    # Dictionary form of the mapping: new (expanded) line index => original line index.
    line_map = Dict{Int, Int}(i => orig_index[i] for i in 1:new_L)

    # Group the discrete new-line indices by original corridor, keeping only corridors that
    # produced more than one new line. Each entry is the list of expanded line indices for one
    # corridor (e.g. [10, 11, 12, 13]). Used later to impose a build-order constraint on these
    # identical parallel lines to remove degenerate (symmetric) solutions.
    new_by_orig = Dict{Int, Vector{Int}}()
    for (i, (p, role)) in enumerate(order)
        role == :new || continue
        push!(get!(new_by_orig, p, Int[]), i)
    end
    line_groups = [new_by_orig[p]
                   for p in 1:L_orig if haskey(new_by_orig, p) && length(new_by_orig[p]) > 1]

    return df, line_map, line_groups
end

@doc raw"""
    line_corridor(pNet_Map::AbstractMatrix, l::Int)

The pair of zones line `l` connects, as a sorted tuple.

Every row of `pNet_Map` has exactly one `+1` (start zone) and one `-1` (end zone) entry. The pair is
returned unordered because the angle-difference limit is symmetric (``\pm\Delta\theta^{\max}``), so
a parallel line of either orientation constrains the same corridor.
"""
function line_corridor(pNet_Map::AbstractMatrix, l::Int)
    #TODO: Will need to update this for sparse pNet_Map in the future
    zones = findall(!=(0), @view pNet_Map[l, :])
    length(zones) == 2 ||
        error("Network line $(l) connects $(length(zones)) zones; expected exactly 2.")
    return minmax(zones[1], zones[2])
end

@doc raw"""
    find_new_corridor_discrete_lines(pNet_Map::AbstractMatrix, DISCRETE_BUILD_LINES::Vector{Int})

The discrete candidate lines that sit on a **new corridor** - one hosting no other, non-candidate
line.

Under DC-OPF every non-candidate line is a fixed line and therefore carries an *always-on*
angle-difference limit for its corridor. A candidate line parallel to one of those needs no limit of
its own: all parallel lines on a corridor share the same angle difference, so the existing line's
limit already applies whether or not the candidate is built. That is true even when the existing
line has zero capacity today (a continuously-expandable new corridor), which is precisely why a
continuous decision cannot gate its corridor's angle limit and why new corridors should be built
with discrete lines instead.

A candidate on a corridor with no such line is the only thing that can supply the corridor's angle
limit, and it must do so *build-gated* - active exactly when a circuit is built. Those are the lines
returned here. They arise from a `Discrete_Build = 1` corridor with no existing capacity, whose
zero-capacity residual row is dropped by [`expand_discrete_build_lines`](@ref).
"""
function find_new_corridor_discrete_lines(pNet_Map::AbstractMatrix,
        DISCRETE_BUILD_LINES::Vector{Int})
    isempty(DISCRETE_BUILD_LINES) && return Int[]
    candidates = Set(DISCRETE_BUILD_LINES)
    # Corridors that already carry an always-on angle limit, i.e. those hosting a non-candidate line.
    backed_corridors = Set(line_corridor(pNet_Map, l)
    for l in 1:size(pNet_Map, 1) if !(l in candidates))
    return [l for l in DISCRETE_BUILD_LINES
            if !(line_corridor(pNet_Map, l) in backed_corridors)]
end

@doc raw"""
    load_network_map_from_list(network_var::DataFrame, Z, L, list_columns)

Loads the network map from a list-style interface
```
..., Network_Lines, Start_Zone, End_Zone, ...
                 1,           1,       2,
                 2,           1,       3,
```
"""
function load_network_map_from_list(network_var::DataFrame, Z, L, list_columns)
    start_col, end_col = list_columns
    mat = zeros(L, Z)
    start_zones = collect(skipmissing(network_var[!, start_col]))
    end_zones = collect(skipmissing(network_var[!, end_col]))
    for l in 1:L
        mat[l, start_zones[l]] = 1
        mat[l, end_zones[l]] = -1
    end
    mat
end

@doc raw"""
    load_network_map_from_matrix(network_var::DataFrame, Z, L)

Loads the network map from a matrix-style interface
```
..., Network_Lines, z1, z2, z3, ...
                 1,  1, -1,  0,
                 2,  1,  0, -1,
```
This is equivalent to the list-style interface where the zone zN with entry +1 is the
starting zone of the line and the zone with entry -1 is the ending zone of the line.
"""
function load_network_map_from_matrix(network_var::DataFrame, Z, L)
    # Topology of the network source-sink matrix
    network_map_matrix_format_deprecation_warning()
    col = findall(s -> s == "z1", names(network_var))[1]
    mat = Matrix{Float64}(network_var[1:L, col:(col + Z - 1)])
end

function load_network_map(network_var::DataFrame, Z, L)
    columns = names(network_var)

    list_columns = ["Start_Zone", "End_Zone"]
    has_network_list = all([c in columns for c in list_columns])

    zones_as_strings = ["z" * string(i) for i in 1:Z]
    has_network_matrix = all([c in columns for c in zones_as_strings])

    instructions = """The transmission network should be specified in the form of a matrix
           (with columns z1, z2, ... zN) or in the form of lists (with Start_Zone, End_Zone),
           but not both. See the documentation for examples."""

    if has_network_list && has_network_matrix
        error("two types of transmission network map were provided.\n" * instructions)
    elseif !(has_network_list || has_network_matrix)
        error("no transmission network map was detected.\n" * instructions)
    elseif has_network_list
        load_network_map_from_list(network_var, Z, L, list_columns)
    elseif has_network_matrix
        load_network_map_from_matrix(network_var, Z, L)
    end
end

function network_map_matrix_format_deprecation_warning()
    @warn """Specifying the network map as a matrix is deprecated as of v0.4
  and will be removed in v0.5. Instead, use the more compact list-style format.

  ..., Network_Lines, Start_Zone, End_Zone, ...
                   1,          1,        2,
                   2,          1,        3,
                   3,          2,        3,
  """ maxlog=1
end
