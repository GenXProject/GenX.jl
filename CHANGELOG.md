# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

## [0.5.0] - 2026-12-23

### Added
- Added `MacroEnergySolvers` (v0.2) as a package dependency, providing shared solver infrastructure used by the Benders decomposition framework.
- Added `Gurobi` as a weak dependency with a `GenXGurobiExt` package extension, making Gurobi support optional and loaded only when the `Gurobi` package is available in the environment.
- Core Benders decomposition framework in new `src/benders/` directory: `benders_planning_problem.jl` (master problem / investment stage), `benders_subproblems.jl` (operational subproblems per representative period), `benders_utility.jl` (shared cut/convergence/logging utilities), and `write_benders_output.jl` (result aggregation from subproblems). Includes `src/configure_solver/configure_benders.jl` for solver configuration.
- VRE-STOR capacity investment support for Benders decomposition via new `src/model/resources/vre_stor/investment_vre_stor.jl`, adding investment decisions and linking constraints for co-located VRE+storage resources in the master problem.
- Benders-specific policy modules for CO2 cap (`co2_cap.jl`), energy share requirement (`energy_share_requirement.jl`), and hydrogen demand (`hydrogen_demand.jl`), ensuring dual prices from each subproblem feed back into optimality cuts.
- Benders-specific resource modules for hydro inter-period linkage (`hydro_inter_period_linkage.jl`) and long-duration storage (`long_duration_storage.jl`), supporting state-of-charge linking across representative periods in the subproblems.
- Benders decomposition documentation: user guide at `docs/src/User_Guide/benders_decomposition.md` and mathematical overview at `docs/src/Model_Concept_Overview/benders_math_overview.md`; updated `docs/make.jl`, `examples_casestudies.md`, `model_configuration.md`, and `developer_guide.md` to cover Benders usage and code structure.
- Benders test suite: `test/test_benders_vs_monolithic.jl` validates that Benders and monolithic solves produce consistent objective values across example systems.
- Added `Run_benders.jl` entry point scripts to example systems 1–5, 7, 10, and 11, enabling Benders decomposition runs for each of those cases.
- A generalized hourly matching policy module.
- Benders decomposition output now writes additional files matching the monolithic solver: `prices.csv`, `reliability.csv`, `storagebal_duals.csv`, `capacityfactor.csv`, `time_weights.csv`, `EnergyRevenue.csv`, `ChargingCost.csv`, `commit.csv`, `start.csv`, `shutdown.csv` (when UCommit≥1), `CO2_prices_and_penalties.csv` (when CO2Cap>0), and `SubsidyRevenue.csv`/`RegSubsidyRevenue.csv` (when MinCap/MinCapReq is active).
- DC-OPF transmission expansion: `NetworkExpansion` can now be combined with `DC_OPF: 1`, so line capacity is a decision variable while the linearized DC power-flow physics (phase angles, flow–angle coupling, angle-difference limits) are still enforced. New `src/model/core/transmission/dcopf_transmission.jl` splits lines into discrete-candidate and fixed sets and applies the flow–angle coupling and angle limits appropriately to each.
- Discrete (integer) transmission builds via a new `DiscreteInvestments` setting flag and a `Discrete_Build` column in `Network.csv`. A corridor flagged `Discrete_Build = 1` is expanded as one or more fixed-size new circuits (`New_Line_Cap_Size_MW`), each with a binary build decision (`vNEW_TRANS_LINES`), instead of the continuous `vNEW_TRANS_CAP` reinforcement. The number of candidate circuits is derived from `floor(Line_Max_Stage_Reinforcement_MW / New_Line_Cap_Size_MW)` at load time, with each candidate becoming its own internal line.
- Build-gated DC-OPF physics for discrete candidate lines: an unbuilt candidate line imposes no flow–angle coupling, so a greenfield corridor constrains phase angles only once at least one circuit is actually built. Candidates on a corridor with no fixed line (`NEW_CORRIDOR_DISCRETE_LINES`) additionally carry a build-gated angle-difference limit, since nothing else can supply the corridor's limit; candidates parallel to a fixed line inherit that line's always-on limit via the shared angle difference. A greenfield discrete corridor emits no zero-capacity residual row at all, preventing an unbuilt corridor from pinning the bus-angle difference of the two zones it would connect.
- Two flow–angle coupling formulations for discrete builds, selected with the `Bilinear_DC_OPF` flag: a big-M relaxation (`Bilinear_DC_OPF: 0`, default) that keeps the model a MILP, and an exact bilinear formulation (`Bilinear_DC_OPF: 1`) that requires a solver supporting bilinear terms (e.g. Gurobi). Per-line big-M values are read from an optional `BigM` column of `Network.csv`.
- Symmetry-breaking constraints on groups of identical parallel discrete candidate lines (`DISCRETE_BUILD_LINE_GROUPS`), imposing a build order to reduce branch-and-bound degeneracy.
- `DiscreteInvestments` additionally enables integer capacity builds for *resources* via a `Discrete_Build` column in the resource CSVs (e.g. `Thermal.csv`), setting the corresponding `vCAP` (and retirement) variables to integer.
- Benders support for DC-OPF expansion, driven by new `benders_settings.yml` flags: `RunTransportModel` (warm-start the cuts with a transport-model relaxation before enforcing DC-OPF), `LPTransportHotstart` and `LPDCOPFHotstart` (LP-relax the planning problem's integer/binary variables for the transport and DC-OPF passes, then restore integrality), and `RegularizationPostHotstart` (keep level-set regularization active after the hot-start passes). When any LP hot-start is enabled, GenX now forces MacroEnergySolvers' own `IntegerInvestment` routine off to avoid a redundant, conflicting integer relaxation.
- New example system `example_systems/12_IEEE_9_bus_DC_OPF_expansion/` and test suite `test/test_DCOPF_expansion.jl` covering monolithic and Benders solves of DC-OPF with continuous and discrete transmission expansion.
- User Guide page `docs/src/User_Guide/dcopf_transmission_expansion.md` documenting the transport vs. DC-OPF models, continuous vs. discrete expansion, the five `Network.csv` corridor scenarios, the Benders hot-start flags, and the recommendation to use discrete builds for greenfield corridors under DC-OPF.
- External electricity markets (`Markets: 1`), in new `src/model/policies/markets.jl`. Zones flagged in `Zones_markets.csv` can buy from and sell to an external market at hourly prices from `Market_price.csv`, within the limits `Market_Max_Buy` and `Market_Max_Sell`. Sales in an hour cannot exceed the zone's generation plus its net imports from other zones, minus its share of transmission losses. Purchases carry the hourly CO2 rate in `Market_emissions.csv`, which counts toward zonal emissions and CO2 caps; sales are not credited. `MarketDualFlow: 0` makes a zone either buy or sell in each hour (adds binary variables). Market costs are reported as `Market purchase costs` and `Market sales revenue` in `costs.csv`, and hourly flows in `market.csv`.
- Markets in time domain reduction: `Market_price.csv` and `Market_emissions.csv` are written to the TDR folder for the representative periods, and `ClusterMarketPrices: 1` in `time_domain_reduction_settings.yml` uses the market prices when clustering.
- Markets in Benders decomposition: each subproblem gets its own hours of the market series, import CO2 counts in the subperiod CO2 cap, the lower bound on each subproblem's cost allows for sales revenue, and the Benders outputs include market costs, `market.csv` and market rows in `power_balance.csv`. `MarketDualFlow: 0` is rejected with Benders.
- New example system `example_systems/13_three_zones_w_markets/`, in which Massachusetts trades with an external market, monolithic test `test/test_markets.jl` (purchase and sale limits, import CO2, cost rows, `market.csv` and the market rows of `power_balance.csv`), and Benders test case `test/benders/13_three_zones_w_markets/`.
- Transmission lines can have a different capacity and loss percentage in each direction, through the optional `Line_Max_Flow_Reverse_MW` and `Line_Loss_Percentage_Reverse` columns of `Network.csv`. Blank cells and missing columns fall back to the forward values, so existing cases are unchanged. Expansion stays symmetric: each MW of reinforcement adds capacity in both directions at the single cost `Line_Reinforcement_Cost_per_MWyr`, so the reverse capacity equals the forward capacity plus a fixed offset. `Line_Loss_Percentage_Reverse` applies when `Trans_Loss_Segments = 1`; with quadratic losses the per-line resistance applies in both directions. A warning is issued when lines have different capacities by direction and `DC_OPF = 1`, and when a line with capacity in only one direction can be expanded, since expansion opens both directions. Multi-stage runs with `NetworkExpansion = 1`, monolithic or Benders, require the offset between reverse and forward capacity to be the same in every stage, and, when `Line_Max_Flow_Possible_MW` bounds the loss constraints (quadratic losses, or linear losses with `UCommit = 1`), require it to be at least the line's stage 1 capacity and not to decrease between stages. Based on the asymmetric transmission work by Sambuddha Chakrabarti (#789).
- New example system `example_systems/14_three_zones_w_asymmetric_transmission/` and test suite `test/test_asymmetric_transmission.jl`.
- New `TimeSeriesFormat` setting to write time-series outputs as gzipped CSV
(`csv.gz`) or Parquet (`parquet`, long layout).
- New `OutputSink` setting to write all outputs as tables in one DuckDB
database (`duckdb`). Parquet and DuckDB output use DuckDB.jl, now a GenX
dependency.
- Method of Morris test, `test/test_methodofmorris.jl`, checking the sensitivity
results for a three-zone case against a stored reference.

- Benders decomposition for myopic multi-stage runs: `Benders: 1` now works with `MultiStage: 1` and `Myopic: 1`, solving each stage as a single-stage Benders problem that starts from the capacities the previous stage reported. Results go to `results_benders`, with the same `costs.csv`, `costs_undiscounted.csv` and multi-stage summary files as a monolithic run. Previously that combination stopped with an error while the model was being built. The staged DC-OPF passes now raise an error in multi-stage runs. See the User Guide section on Benders with multi-stage planning. Example 6 gains a `Run_benders.jl`, which runs without its CO2 cap.
- Benders decomposition for perfect-foresight multi-stage runs: with `MultiStage: 1`, `Myopic: 0` and `Benders: 1`, one Benders run solves all stages together, in place of dual dynamic programming. The planning problem holds every stage's investment decisions, tied together by the same links dual dynamic programming enforces between stages, and there is one subproblem per representative period of every stage, its costs discounted to present value. With markets, each subproblem's lower bound for market sales is discounted the same way. Results are written per stage to `results_benders`, as for myopic runs.
- Time domain reduction records SHA-256 hashes of the inputs it reads (`time_domain_reduction_settings.yml` and the time series in the system folder) in `tdr_input_hashes.yml` in the `TimeDomainReductionFolder`. Existing time domain reduced files are reused only if the inputs are unchanged, in every stage of a multi-stage case; otherwise time domain reduction is performed again, so the folder no longer needs to be deleted by hand after changing the inputs. Folders created by an earlier version of GenX have no hashes and are clustered again once (#889, #894).

### Changed
- Renamed the `Network.csv` column `Line_Max_Reinforcement_MW` to `Line_Max_Stage_Reinforcement_MW`, to make clear that it limits the capacity added to a line within one stage, in single-stage and multi-stage runs alike (in multi-stage runs `Line_Max_Flow_Possible_MW` caps the total across stages). The old name is deprecated but still accepted, with a deprecation message; a file with both columns raises an error. The same rule now applies to the deprecated `Reg_Req_Percent_Load` and `Rsv_Req_Percent_Load` columns of `Operational_reserves.csv`, which share the new `rename_deprecated_column!` helper. When a required column is missing under both names, the error names the file that was loaded (including a legacy `Reserves.csv`) and both column names.
- **Breaking (output):** the `Transmission_NetExport` row of `power_balance.csv` is renamed `Transmission_NetImport`, in monolithic and Benders runs. The values are unchanged: the row has always reported net imports into the zone (positive when the zone imports), so the old name had the sign backwards. Scripts that read this row by name need the new name (#853).
- **Breaking (output):** the rows of `costs.csv`, `costs_undiscounted.csv`, `costs_multi_stage.csv`, `costs_undiscounted_multi_stage.csv` and `planning_problem_costs.csv` now carry plain-English names instead of short codes, for example `Total cost` for `cTotal`, `Fixed costs` for `cFix` and `Variable O&M costs` for `cVar`. Scripts that read these files by row code need the new names; the User Guide's `costs.csv` table lists every name with its former code (#842).
- Fixed costs are now split into investment and fixed O&M. Every fixed-cost expression has an investment part and a fixed O&M part, for example `eCInv` and `eCFom` with `eCFix = eCInv + eCFom` (likewise for storage energy and charge capacity, every co-located VRE+storage component and Allam Cycle LOX), with system totals `eTotalCInv` and `eTotalCFom`. The objective is unchanged. `costs.csv` (including `costs_undiscounted.csv` in multi-stage runs) gains `Investment costs` and `Fixed O&M costs` rows, which add up to `Fixed costs` (#809, #890).
- `cost_breakdown` is now the combination of `fixed_cost_breakdown` (investment and fixed costs) and `operational_cost_breakdown` (operating costs), so that Benders runs can take the first from the planning problem and sum the second over the subproblems. Monolithic cost outputs are unchanged.
- `write_costs` split into `cost_breakdown`, which attributes each cost term to a resource, and `assemble_costs`, which applies scaling and builds the table. System totals and zone columns are now derived from one attribution rather than accumulated independently, so the zone columns sum to the `Total` column by construction. This is groundwork for multi-stage cost discounting.
- `capacity_decisions.jl` refactored to support both monolithic and Benders decomposition modes, cleanly separating capacity (master problem) and operational (subproblem) variables.
- `generate_model.jl` updated to route model construction through Benders subproblem or monolithic paths based on the `Benders` settings flag.
- In multi-stage runs, the constraint fixing a co-located VRE+storage resource's existing inverter capacity to its input value (`cExistingCapDC`) is now built in `investment_discharge_vre_stor!`, next to the variable it constrains and the existing-capacity constraints of the other components, rather than in the operational `inverter_vre_stor!`. Monolithic results are unchanged. Under Benders, investment and operations are built into separate models, and the constraint has to sit with the investment decisions.
- Removed support for Julia 1.6-1.8
- Removed support for Julia 1.9 (minimum is now Julia 1.10, the LTS release)
- Updated tests to run with a Project.toml so we can specify HiGHS version to avoid test hanging
- All time-series outputs are now written through one function,
`write_timeseries`, from a `TimeSeriesOutput`, and other output tables through
`write_table`. Default CSV output is unchanged.
- GenX now allows CSV.jl 1 as well as 0.10.
- Removed the unused dependencies DataStructures, NearestNeighbors and
RecursiveArrayTools. NearestNeighbors is still installed through Clustering, and
is no longer capped by GenX's compat bounds.

### Fixed
- Writing `capacity.csv` no longer fails for MIP runs with solvers that provide no duals (e.g. Gurobi's `Unable to retrieve attribute 'Pi'`). `CapacityConstraintDual` is reported as zero in that case (#897).
- With `NetworkExpansion: 0`, `Discrete_Build` in `Network.csv` is now ignored and each corridor stays one fixed line. Previously, with `DiscreteInvestments: 1`, discrete corridors were still split into extra 0 MW lines that nothing marked as buildable; under DC-OPF these pinned the corridor's angle difference to zero and could make a no-build baseline infeasible.
- Multi-stage runs (`MultiStage: 1`) with any `Discrete_Build = 1` transmission line now stop with an error. That combination is not yet supported: `Line_Max_Flow_Possible_MW` capped each split row instead of the corridor's total, and discrete candidates also received a continuous build variable.
- Time domain reduction of multi-stage cases with `MultiStageConcatenate: 1` no longer fails with a `MethodError` from `get_demand_dataframe` when writing each stage's `Demand_data.csv`.
- Quadratic transmission losses (`Trans_Loss_Segments` ≥ 2) no longer fail with a `MethodError` when computing the loss coefficient, which squared the `kV` vector with `^` rather than `.^`.
- `Network.csv` values outside their valid range now give a warning that names the column and lines: a negative `Line_Max_Flow_MW`, or a `Line_Loss_Percentage` outside [0, 1) (it is a fraction, so a value of 1 or more is most likely a percentage). These files previously loaded with no message, and still load.
- The input guide now gives the column names that quadratic transmission losses read, `Line_Resistance_Ohms` and `Line_Voltage_kV`, rather than `Ohms` and `kV`.
- The input guide no longer says `Line_Max_Reinforcement_MW` (now `Line_Max_Stage_Reinforcement_MW`) is unused in multi-stage runs. It limits the capacity added to a line in each stage, in single-stage and multi-stage runs alike; `Line_Max_Flow_Possible_MW` limits the total across stages.
- The full-year reconstruction of time-series outputs (`OutputFullTimeSeries: 1`) now labels every hour once when `WeightTotal` is not a whole number of representative periods. The hours after the last whole period depended on how many header rows a file had: outputs with an `AnnualSum` row (such as `power.csv`) skipped the first of them, and outputs with one header row (such as `prices.csv`) repeated the last hour of the last whole period. Those files now repeat the last hours of the year, as files with two header rows already did.
- `planning_problem_costs.csv` (single-stage Benders) now takes its fixed costs from the same per-resource breakdown as `costs.csv`. Its `Fixed costs` previously left out the fixed costs of co-located VRE+storage components (inverter, solar, wind, storage, electrolyzer and asymmetric charge/discharge capacity), and its zone columns also left out Allam Cycle LOX plants. The file also gains `Investment costs` and `Fixed O&M costs` rows.
- Corrected investment and operational constraints in `allamcyclelox.jl` that caused incorrect capacity accounting for the Allam Cycle with LOX storage resource type.
- Fixed effective capacity calculation in the capacity reserve margin subproblem for co-located VRE+storage resources with long-duration storage.
- The Benders planning problem no longer multiplies the operating-cost approximations `vTHETA` by `ObjScale`. Each one approximates a subproblem objective that already includes `ObjScale`, so with `ObjScale ≠ 1` operating costs were weighted by `ObjScale²` against investment costs, and the reported upper bound was off as well (by 12% on example 1 with `ObjScale: 2`). Results with the default `ObjScale: 1` are unchanged.
- With markets, the Benders lower bound on each `vTHETA` now allows for all the revenue the market can bring in its subperiod, sales at positive prices and purchases at negative prices, times `ObjScale`, the units of the subproblem objective `vTHETA` approximates. It counted sales only, without `ObjScale`, so it could cut off subproblem objectives the market makes negative: the lower bound then ended above the optimum and Benders stopped with a negative gap at a costlier plan. On test case 13 with its CO2 cap off, this happened with market prices raised twentyfold and `ObjScale: 2`, and with buy prices made negative and `ObjScale: 0.5`. Results are unchanged when no buy price is negative and `ObjScale` is 1.
- Benders runs now carry the state of charge of long-duration storage (`LDS = 1`) and long-duration hydro across representative periods. Two parts of the coupling were missing. The planning problem built the inter-period state-of-charge variables and constraints only when its inputs carried `SubPeriod_Index`, a key that only the per-period subproblem inputs have, so it never built them; it now builds them when its inputs carry `Period_Map`. And each subproblem, which holds a single representative period, kept these resources in the circular start-of-period balance as well as in the long-duration one meant to replace it, which held the period's net change in state of charge at zero; they are now left out, as co-located VRE+storage resources already were, and the Benders `storagebal_duals.csv` takes their first-hour duals from the long-duration balance, as monolithic runs do. Benders therefore converged to the optimum without long-duration storage: on test case 1 with wind and solar available in one representative period only and cheap storage, 3133 instead of 685, and with a 500-hour hydro reservoir added instead, 4832 instead of 4748. Benders results change for any case with long-duration storage or hydro; co-located VRE+storage is not affected.
- A Benders run that stops with a large negative gap, meaning its upper bound fell below its lower bound, is no longer reported as `OPTIMAL` in `status.csv`, and now triggers the non-convergence warning. A negative gap within `ConvTol` still counts as converged.
- Benders `capacityfactor.csv` now takes capacities from the planning solution Benders reported, matching `capacity.csv` and the dispatch, rather than from the planning problem's last solve, which can be a different point.
- Benders output writing no longer fails for single-zone cases (missing `LOSS_LINES`) or when the output folder does not exist yet.
- The Benders planning problem no longer fails to build when a resource can be neither built nor retired (`New_Build: 0`, `Can_Retire: 0`). That resource's total capacity is a constant, or a single variable in multi-stage runs, rather than an affine expression, and its variables were read as if it were one.
- Co-located VRE+storage resources no longer fail to build when an asymmetric DC discharge component has `Max_Cap_Discharge_DC_MW` or `Min_Cap_Discharge_DC_MW` set, or, in multi-stage runs, when any resource has an asymmetric DC charge component. These three attributes were looked up by their capitalized input names, but resource attributes are stored lowercase.
- In multi-stage runs, `capacity.csv` now reports the starting energy capacity of co-located VRE+storage resources that was carried over from the previous stage, rather than the stage's input `Existing_Cap_MWh`. From stage 2 on, `StartEnergyCap` and `EndEnergyCap`, and with them `capacities_energy_multi_stage.csv`, were wrong whenever the carried-over capacity differed from the input, as it does once an earlier stage builds or retires storage energy. `vre_stor_capacity.csv` was already right.
- Fix writing of net revenue to include all sources of revenue, not just energy revenue (#855).
- Per-zone `Variable O&M costs` in `costs.csv` now includes charge and discharge variable O&M for symmetric co-located VRE+storage resources. The per-zone block reused the `VS_ASYM_*` sets that the fixed-cost block above it had built, but those contain only resources with a charge/discharge flag of 2, whereas the O&M expressions are declared over the broader `VS_STOR_*` sets. Symmetric storage O&M was therefore counted in the objective and in the `Total` column but omitted from every zone column. System totals are unchanged.
- Myopic multi-stage runs now reject a resource with a positive investment cost and a `Capital_Recovery_Period` of 0, as perfect-foresight runs already did. Such a resource has no years over which to spread its annuity, so the cost cannot be represented; it previously passed validation only because myopic runs skip the overnight-capital-cost conversion entirely.
- Cost output rows with no zonal attribution (`Unmet operating reserve penalty`, `Network expansion costs`, `Unmet policy penalty`, and the `Grid connection costs (memo)` row) are now written as empty cells rather than `"-"`, in both `costs.csv` and `planning_problem_costs.csv`. A string placeholder forced the whole zone column to be read back as text, so arithmetic on it failed; empty cells read back as missing values while the column stays numeric. Scripts that test for the literal `"-"` need updating.
- Multi-stage cost outputs are now reported on a consistent basis. Each stage's `costs.csv` is the present value at the start of the modeling horizon, which is what the objective function weighs, and a companion `costs_undiscounted.csv` gives the cash flow over the stage with no time value. `costs_multi_stage.csv` and the new `costs_undiscounted_multi_stage.csv` stack the per-stage columns without further scaling, so summing a row across stages gives the cost over the whole horizon. The `Total cost` row is restored to the summary; it was previously dropped on the incorrect grounds that it contained the cost-to-go term.
- Myopic multi-stage cost reports now include the investment annuities falling beyond the stage being solved. The myopic objective charges only one year of each annuity, so those payments are added back when reporting, making myopic and perfect-foresight results comparable.
- Age-based retirement now measures a technology's life from the start of the stage it was built in to the start of the current stage, rather than to the end of the current stage. Capacity reaching end of life part way through a stage stays available for that whole stage and retires at the beginning of the next. This only differs when stages have unequal lengths; runs with equal stage lengths are unchanged.
- Multi-stage operating costs are now discounted as if incurred at the end of each year, matching how investment annuities are already discounted. `OPEXMULT` changes from `sum 1/(1+DR)^(j-1)` to `sum 1/(1+DR)^j`, so an operating dollar and an annuity dollar in the same year carry the same weight. Previously the two differed by a factor of (1+DR), biasing the model slightly toward capital-intensive builds. Perfect-foresight objective values fall accordingly; investment costs are unaffected, and myopic runs are unchanged since they use OPEXMULT = 1.
- The general discount rate in `multi_stage_settings.yml` is now called `DiscountRate` rather than `WACC`. The old name collided with the per-resource `WACC` column of `Resource_multistage_data.csv`, which is a different quantity: one is the planner's time value of money, the other a technology's cost of capital. `WACC` is still accepted and translated with a deprecation warning, so existing cases keep working; setting both keys is an error.
- Multi-stage investment annuities are now discounted at the general discount rate from `multi_stage_settings.yml` rather than at each technology's or line's own `WACC`. A technology-specific cost of capital belongs in the annualized investment cost input; the discount rate on the annuity stream represents the planner's time value of money, so two resources with the same annuity and recovery period are now weighted identically. The `WACC` and `WACC_*` columns of `Resource_multistage_data.csv` and the `WACC` column of `Network.csv` are still read but no longer affect results; previously a missing resource WACC defaulted to zero, leaving those annuities undiscounted, and a missing `Network.csv` column raised an error. Perfect-foresight objective values change for any resource whose WACC differed from the discount rate. A warning is issued, once per run, when any of these columns holds a value that differs from the discount rate.
- Myopic multi-stage runs with `WriteIntermittentOutputs: 1` now set the current stage before writing each stage's outputs, rather than leaving it at the final stage. Only reachable when `OutputFullTimeSeries` and `TimeDomainReduction` are also on, in which case `full_time_series_reconstruction` read the wrong stage's `Period_map.csv`.
- `costs.csv` now accounts for every term that reaches the objective function, so `Total cost` equals the sum of its component rows. Capacity-reserve-margin virtual charge and discharge costs join `Variable O&M costs`; the hourly matching slack, the multi-stage retrofit lifetime slack, and the two long-duration storage slack penalties (`eObjSlack`, `eObjSlackVreStor`) join `Unmet policy penalty`. Start-up fuel is now summed over all resources, matching `eTotalCFuelStart`.
- Corrected the resource set used for co-located VRE+storage AC discharge variable O&M in `eTotalCVarStor` (`vre_stor.jl`). The term summed `eCVar_Discharge_AC` over `AC_CHARGE` instead of `AC_DISCHARGE`, so resources with `STOR_AC_DISCHARGE` set but not `STOR_AC_CHARGE` (or vice versa) were charged the wrong AC discharge O&M in the objective function. No example system exercises this path, as all co-located cases set both flags to 0.
- `costs.csv` now includes the electrolyzer component's fixed cost (`eTotalCFixElec`) in the system-wide `Fixed costs` total. Previously this term was counted in the per-zone columns but omitted from the `Total` column, so the zone columns did not sum to the total for co-located VRE+storage resources with an electrolyzer component.
- Time domain reduction no longer returns NaN demand for a zone whose demand falls entirely outside the representative periods; that zone's demand is now zero in the reduced series and a warning names the zone. A zone with zero demand in every hour no longer stops time domain reduction with a "column not found" error when extreme periods are off (#863).
- The Method of Morris failed on Windows with a `SystemError`: it silenced each solve
by opening `/dev/null`, which only exists on Linux and macOS. It now uses
Julia's `devnull`.
- Track multi-stage discharge capacity builds and retirements in MW instead of units, fixing infeasibilities
and under-retirement when committed unit sizes change between stages (#912). Discrete-build resources
outside unit commitment are converted from units to MW too.
- Link VRE-storage AC/DC charge and discharge retirement decisions to multi-stage retirement tracking.
- Multi-stage runs no longer lose the capacity a resource built in earlier stages when `New_Build` and `Can_Retire` are both 0 in a later stage, in myopic and perfect-foresight runs, with or without Benders. If the resource could build `Max_Cap_MW` capacity or retire, all its capacities are carried over, including components it cannot build. A resource that could only build another component, such as the energy capacity of a battery with `Max_Cap_MW = 0`, now keeps what it built of that component, whether or not `New_Build` is later set to 0; its other capacities still follow each stage's input files. **Results may change:** for capacity that is now carried over, the existing capacity in later stages' input files (e.g. `Existing_Cap_MW`) is ignored (#916).
- Multi-stage runs now stop with an error if the stages do not list the same resources in the same order. Capacity is carried between stages by row order, so a different order silently gave one resource's capacity to another. Cases that rename a resource between stages need the same name in every stage.
- Fix model construction with thermal resources when operational reserves are enabled and unit commitment is disabled (#906).

### Deprecated
- The `Min_Power` column of `Hydro.csv` and `min_power(r::Hydro)` are deprecated in favour of `Min_Flow` and `min_flow(r::Hydro)`, since the value is a minimum outflow (generation plus spillage). `Min_Power` is still read when `Min_Flow` is absent (#864).

## [0.4.6] - 2026-01-06

### Fixed

- Got rid of brodcast operator in `src/write_outputs/capacity_reserve_margin/write_virtual_discharge.jl` for preventing error with Julia 1.6 (#885)

## [0.4.5] - 2025-07-07

### Added
- New resource type: Allam Cycle with Oxygen Storage (#772).
- Caching of `derating_factor` to improve performance in model generation (#834).
- Default option, `"EnableJuMPDirectMode"`, to build the model more efficiently.
Models running with, non-default, solvers Cbc and Clp will fail unless
`"EnableJuMPDirectMode"` is set to false (#835).
- Improve `@expressions` performance by pre-processing sets (#815).

### Fixed
- Fix call to `get_retirement_stage` by casting `lifetime` to integer (#840).
- Modify `storage_all.jl` to prevent micro-charging/discharging close to capacity (#836).

### Changed
- Replace `+=` and `-=` with `add_to_expression!` and `add_similar_to_expression!`
in several modules to improve performance (#826).
- Separate myopic logic and DDP logic in the GenX multi-stage code into distinct 
functions (#810).

## [0.4.4] - 2025-02-04

### Added
- Add Windows OS to GitHub Actions test matrix.

### Fixed
- Fix path manipulation crash on Windows with TDR & reconstruction (#827).

## [0.4.3] - 2025-01-29

### Changed
- Changed the output filename for RSV from `reg_dn.csv` to `reserves.csv` (#814).
- Created link in the thermal doc page to fuels page for piecewise linear cost curve documentation (#820).
- Doc rendering fix in fuel.jl (#821).

### Fixed
- Fixed capacity reserve margin formulation for asymmetric storage
when OperationalReserves is on. (#818)

## [0.4.2] - 2024-12-23

### Added
- Fusion plant optional features for thermal plants (#743).
- Support for reusing the same Gurobi environment for multiple solves when 
number of concurrent Gurobi uses is limited (#783).
- Additional long-duration storage constraints to bound state of charge in 
non-representative periods (#781).
- New version of `add_similar_to_expression!` to support arrays of `Number`s. (#798)
- New settings flag `LDSAdditionalConstraints` to provide flexibility in 
activating new long-duration storage constraints (#781). Can be set in the GenX 
settings file (PR #801).

### Changed
- The `charge.csv` and `storage.csv` files now include only resources with 
charge and storage variables (#760 and #763).
- Deduplicated docs on optimized scheduled maintenance for thermal resources (#745).
- Removed the `CapRes_*` columns from `Network.csv` since they were not being used (#784).

### Fixed
- Add constraint to ensure that electricity charged from the grid cannot exceed 
the charging capacity of the storage component in VRE_STOR (#770).
- Update `getproperty` function for vectors of resources to ensure compatibility 
with Julia v1.11 (#785).
- Fixed cost calculation in `write_costs.jl` when no resources are present in 
a zone. (#796)
- Added `eTotalCMaxCapSlack` to calculation of `cUnmetPolicyPenalty` in 
`write_costs.jl` (#806).

## [0.4.1] - 2024-08-20

### Added
- Objective scaler for addressing problem ill-conditioning (#667)
- Workflow that ensures that CHANGELOG.md and the version number are updated (#711)
- Print GenX version at startup and export it to disk (#712)
- Option to output results with time series reconstructed for the entire year (#700)
- Default settings in multitage optimization (#703)
- Option to write results after each iteration of a multistage run (Myopic) (#704)
- Option to precompile `run_genx_case!` and `cluster_inputs` to speedup TTFX of GenX (#718)
- Co-location of electrolyzers to VRE_STOR and enabled regional hydrogen production limits (#678)

### Fixed
- Formatting and images in tutorials 3, 5, 6, and 8 to address issue #697 (#698)
- `devbranch` in the docs `make.jl` file to track the develop branch (#710)
- `TDR` to load `Fuels_data.csv` w/wo optional `None` column (#720)
- Include comprehensive list of all settings flags (that are currently in GenX) in the docs (#721)
- Allow `load_vre_stor_variability!` to load only wind or solar resources as 
part of the VRE_STOR module (#728)
- Typo in HydrogenMinimumProduction setting key (#746)
- Default value of `Cap_Size` attribute for thermal generators (#747)
- Text to doc pages for retrofits (#730)

### Changed
- Generalized the cHourlyMatching constraint in electrolyzer.jl and implemented it similarly 
to the other policies, making it easier for developers to add further contributions 
to the constraint (#725).

## [0.4.0] - 2024-03-18

### Added
- Feature CO2 and fuel module (#536)
  Adds a fuel module which enables modeling of fuel usage via (1) a constant heat rate and (2)
  piecewise-linear approximation of heat rate curves.
  Adds a CO2 module that determines the CO2 emissions based on fuel consumption, CO2 capture
  fraction, and whether the feedstock is biomass.
- Enable thermal power plants to burn multiple fuels (#586)
- Feature electrolysis basic (#525)
  Adds hydrogen electrolyzer model which enables the addition of hydrogen electrolyzer
  demands along with optional clean supply constraints.
- Add ability of storage to contribute to capacity reserves (#475)
- Add Co-located VRE+Storage Module (#523)
- Add output for dual of capacity constraint (#473)
- Add PR template (#516)
- Validation ensures that resource flags (THERM, HYDRO, LDS etc) are self-consistent (#513).
- Maintenance formulation for thermal-commit plants (#556).
- Add new tests for GenX: three-zone, multi-stage, electrolyzer, VRE+storage,
  piecewise_fuel+CO2, and TDR (#563 and #578).
- Added a DC OPF method (#543) to calculate power flows across all lines
- Added write_operating_reserve_price_revenue.jl to compute annual operating reserve and regulation revenue.
  Added the operating reserve and regulation revenue to net revenue (PR # 611)
- Add functions to compute conflicting constraints when model is infeasible if supported by the solver (#624).
- New settings parameter, VirtualChargeDischargeCost to test script and VREStor example case. The PR 608 attempts to
  introduce this parameter as cost of virtual charging and discharging to avoid unusual results (#608).
- New settings parameter, StorageVirtualDischarge, to turn storage virtual charging and discharging off if desired by the user (#638).
- Add module to retrofit existing resources with new technologies (#600).
- Formatted the code and added a format check to the CI pipeline (#673).
- Add check when capital recovery period is zero and investment costs are 
  non-zero in multi-stage GenX (#666)
- Added condition number scaling added to objective function (#667)
- Added versioned doc-pages for v0.3.6 and v0.4.0
- Added a warning message in write_costs_multistage mentioning th approximate value of costs currently.

### Fixed
- Add constraint in mga to compute total capacity in each zone from a given technology type (#681)
- New settings parameter MGAAnnualGeneration to switch between different MGA formulations (#681)
- Add validation for `Can_Retire` column in multi-stage GenX since the current implementation 
  does not allow a resource to switch from can_retire = 0 to can_retire = 1 between stages. (#683)
- Add tutorials for running GenX (#637 and #685)
- Add writing of multistage stats during optimization with foresight (#687)
- Fix docstring in operational_reserves.jl (#690)
- Fix docstring in energy_share_requirement.jl (#692)
- Set MUST_RUN=1 for RealSystemExample/small_hydro plants (#517).
  Previously these plants had no resource flag set, and so they did not contribute to the power balance.
  As these plants are now useful, the objective in these cases is slightly lower.
- Assign correct investment cost per stage in objective function initialization for multi-stage runs (#530)
- Fix name of Fixed_OM_Cost_Charge_per_MWyr when reading from Generators_data in multistage code. (#533)
  Previously there was a typo in this in the multistage code that led to a silent bug, which affects outputs,
  for anyone running non-myopic multistage GenX with asymmetric storage.
- Fix computation of cumulative minimum capacity retirements in multistage GenX (#514)
- Fix access of eELOSSByZone expr before initialization (#541)
- Correctly write unmet reserves (in reg_dn.csv) (#575)
- Correctly scale total reserves column (in reg_dn.csv) (#594)
- Add validation for `Reg_Max` and `Rsv_Max` columns in `Generators_data.csv` when `MUST_RUN` is set to 1 (#576)
- Fix scaling of transmission losses in write_transmission_losses.jl (#621)
- Fix cost assignment to virtual storage charge/discharge - issue #604 (#608)
- Fix modeling of hydro reservoir with long duration storage (#572).
- Fix update of starting transmission capacity in multistage GenX
- Fix write_status with UCommit = WriteShadowPrices = 1 (#645)
- Fixed outputting capital recovery cost to 0 if the remaining number of years is 0 (#666)
- Updated the docstring for the initialize_cost_to_go function and adjusted the formula for the discount factor to reflect the code implementation (#672).
- Fix write_multi_stage_cost.jl: add discount with OPEX multipliers to cUnmetPolicyPenalty (#679)
- Fix DF calculation in DDP to make it more generic for variable length stages (#680)
- Fix write_power_balance.jl: add additional two columns ("VRE_Storage_Discharge" and "VRE_Storage_Charge") for VRE_STOR

### Changed
- Use add_to_expression! instead of the += and -= operators for memory performance improvements (#498).
- Generally, 'demand' is now used where (electrical) 'load' was used previously (#397).
- `Load_data.csv` is being renamed to `Demand_data.csv`.
- `Load_MW_z*` columns in that file are renamed to `Demand_MW_z*`.
- In `Reserves.csv`, `Reg_Req_Percent_Load` and `Rsv_Req_Percent_Load` are renamed to `..._Demand`.
- `Load` and `LoadWeight` keys in the `time_domain_reduction_settings.yml` file are renamed to `Demand`, `DemandWeight`.
- The `New_Build` column in `Generators_data.csv` has been separated into two: `New_Build` and `Can_Retire` (#392).
  Values in each column are {0,1}.
- Separate proprietary JuMP solvers from the GenX package.
  This allows users of Gurobi or CPLEX to use them without modifying
  the source code of the GenX package directly. This is a key step in publishing
  GenX as a proper Julia package. This does require change to the Run.jl files,
  to specify the solver. (#531)
- In the examples, change Reg_Max and Rsv_Max of any MUST_RUN generators to 0.
  This mitigates but does not fully fix (#576).
- Expressions of virtual charging and discharging costs in storage_all.jl and vre_stor.jl
- The input file `Generators_data.csv` has been split into different files, one for each type of generator.
  The new files are: `Thermal.csv`, `Hydro.csv`, `Vre.csv`, `Storage.csv`, `Flex_demand.csv`, `Must_run.csv`,
  `Electrolyzer.csv`, and `Vre_stor.csv`. The examples have been updated, and new tests have been added to
  check the new data format (#612).
- The settings parameter `Reserves` has been renamed to `OperationalReserves`, `Reserves.csv` to
  `Operational_reserves.csv`, and the `.jl` files contain the word `reserves` have been renamed to
  `operational_reserves` (#641).
- New folder structure for a GenX case. The input files are now organized in the following folders: `settings`, 
  `policies`, `resources` and `system`. The examples and tests have been updated to reflect this change. 
- New folder structure implemented for `example_system`. This folder now consists of nine separate folders each pertaining to a different case study example,
  ranging from the ISONE three zones, with singlestage, multistage, electrolyzers, all the way to the 9 bus IEEE case for running DC-OPF.
- Pruned HiGHS solver settings to the necessary minimum (#668)
- Changed deploydoc URL to GenX.jl (#662)

### Deprecated
- The above `load` keys, which generally refer to electrical demand, are being deprecated.
  Users should update their case files.
  For now this is done in a backward-compatible manner, and @info reminders are written to the log to prompt the user to update.
  "Load" now typically refers only to the transferrence of data from files to memory,
  except for a few places such as the common term "value of lost load" which refers to non-served demand (#397).
- `New_Build = -1` in `Generators_data.csv`: instead, use `New_Build = 0` and `Can_Retire = 0`.
- The matrix-style input of the grid for Network.csv is deprecated in favor a column-style input.
  Instead of columns z1, z2, ... with entries -1, 0, 1, use two columns: Start_Zone, End_Zone (#591).

## [0.3.6] - 2023-08-01

### Fixed

- Order of slack policy constraint declarations (#464)
- Sign error in the Maximum Capacity Requirement slack constraint term (#461)
- Remove outdated HiGHS setting `simplex_dualise_strategy` (#489)
- Fix bug in LDES outputs (#472)
- Updated README with new instructions for running GenX through Julia REPL terminal (#492)
- Fix factor of 0.5 when writing out transmission losses. (#480)
- Fix summation error when a set of hours is empty (in thermal_commit.jl).
- Fix access to eELOSSByZone expr before initialization (#541)
- Fix modeling of hydro reservoir with long duration storage (#572).
- Fix computation of cumulative minimum capacity retirements in multistage GenX (#514)
- Fix update of starting transmission capacity in multistage GenX

### Changed

- Eliminate 'Axis contains one element' warning (seen when LDS is used) by combining two constraints (#496).

## [0.3.5] - 2023-05-18

### Added

- Added ability to apply run_timedomainreduction to multistage problems (#443).
- Added a description of how to use time domain reduction (#426).
- Validation: against trying to perform time domain reduction (clustering)
  on data which has already been clustered.
- This changelog (#424).

### Fixed

- Added ability for CPLEX handle the Pre_Solve key (#467).
- run_timedomainreduction did not support multi-stage problems (#441).
- Not having a changelog (#423).

### Changed

- The columns `Rep_Periods`, `Timesteps_per_Rep_Period`, and `Sub_Weights` are now required in `Load_data.csv`
  for all cases (#426).

### Removed

- The settings key `OperationsWrapping`. Its functionality has now been folded into the
  `TimeDomainReduction` setting. Using the key now will print a gentle warning (#426).

## [0.3.4] - 2023-04-28

### Added

- Validation of the time basis in `load_data.csv` (#413).
- Arbitrary option keys can be passed to Solvers (#356).
- Validation for OperationWrapping and TimeDomainReduction settings (#337).
- Ability to use *'slack variables'* to violate policy constraints---at a cost (#328, #435).
- Documented minimum up & down-time constraints (#324).
- Validation preventing two columns of input data with the same name (#309).
- Fuel type `None` is no longer need to be listed as a column in `fuels_data.csv`, e.g. for solar panels (#303).
- Non-varying generators (e.g. thermal generators) no longer need to be listed in `generators_variability.csv` (#303).
- Ability to load the transmission network representation from lists rather than a matrix (#292).
- Maximum Capacity Requirement *policy constraint*.
- New `run_genx_case!` function for use in scripts.
- New `run_timedomainreduction!` function for pre-clustering a case.
- Improved documentation.

### Fixed

- Corrected the interaction of Reserves and Regulation policies with ramp rates (#415).
- Removed the useless `MinCapTag` column from examples (#380).
- Removed invalid `BarObjRng` key from gurobi settings (#374).
- Default `crossover` or `run_crossover` settings (#363).
- HYDRO resources now allow the period map to be loaded (#362).
- Numbering in documentation (#330).
- Correct scaling of emission outputs (#322).
- Add transmission losses to ESR constraints (#320).
- Author's name spelling in docs (#317).
- Unset executable bits on files (#297).
- Morris method example now runs.
- Various other settings issues with example cases.

### Changed

- Simplified the `Simple_Test_Case` example (#414).
- SmallNewEngland/Onezone example now uses linearized unit committment by default (#404).
- Removed the unused dependency BenchmarkTools (#381).

### Removed

- The unmaintained MonteCarlo code (#357).
- License blocks from most file headers (#353).
- Extra `LDS` columns from several examples (#312).
- SCIP from the Project and from documentation.

