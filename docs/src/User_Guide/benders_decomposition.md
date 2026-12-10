## Benders Decomposition

Benders Decomposition is a powerful optimization technique used to solve large-scale problems by breaking them into a smaller master problem and one or more subproblems. The master problem contains a set of "complicating variables" that, once fixed in the subproblems, makes the subproblems easier to solve. The algorithm works iteratively: it solves the master problem, fixes that solution in the subproblems, solves the subproblems, and then returns cuts (typically dual information) back to the master problem that refine the solution space. This process of passing information (primal and dual variables) between the master and subproblems continues until an upper and lower bound converge. For further details on Benders decomposition in capacity expansion models, please see this paper by [Jacobson et al.](https://pubsonline.informs.org/doi/abs/10.1287/ijoo.2023.0005) ([preprint](https://arxiv.org/abs/2302.10037)) or this paper by [Pecci and Jenkins](https://ieeexplore.ieee.org/abstract/document/10829583) ([preprint](https://arxiv.org/abs/2403.02559)). The mathematical formulation for the capacity expansion model and how it is decomposed is shown in more detail in the [Benders Decomposition Overview](@ref).

Benders decomposition can be especially useful when the problem can be decomposed with several independent subproblems. This is because the subproblems can each be solved in parallel after the master problem solve is complete. GenX exploits this ability by decomposing the problem in time and solving with representative time periods, such that the linking between time periods is only captured inside the master problem. This allows for each representative period to be solved independently in parallel during a single iteration of Benders. For this reason, it is generally advised that the user provide their data as representative periods or to use the time domain reduction capability of GenX, which automatically creates the representative periods for use in Benders.


Benders decomposition is accessed by setting `Benders: 1` in the `genx_settings.yml` file. In addition, the user must  planning problem and subproblem solver settings as `[solver_name]_benders_planning_settings.yml` and `[solver_name]_benders_subprob_settings.yml` as well as a settings files for Benders called `benders_settings.yml`. Internally, GenX calls [MacroEnergySolvers.jl](https://github.com/macroenergy/MacroEnergySolvers.jl/tree/main) to run the Benders algorithm. The settings which can be passed to the `benders_settings.yml` file are shown in the following table and are frequently equivalent to the MacroEnergySolvers settings. 

|**Parameter** | **Allowed Values** |**Description**|
| :------------ | :-----------|:-----------|
| MaxIter | $\in \mathbb{Z}_+$ | Maximum number of Benders iterations
| MaxCpuTime | $\ge 0$ | Wall-clock time limit in seconds|
| ConvTol | $\in (0, 1]$|  Relative optimality-gap convergence tolerance (\|UB - LB\| / \|UB\| ≤ BD_ConvTol → converged) |
| StabParam | $\in [0, 1]$ | Level-set stabilisation parameter; 0.0 = disabled  |
| ThetaLB | $\in \mathbb{R}$ | Lower Bound on a subproblem objective; default is zero, but should be set to lower value if subproblems can have negative objectives |
| StabDynamic | $\{true, false\}$ | Dynamic (Magnanti–Wong / in-out) stabilisation; false = disabled |
| IntegerInvestment | $\{true, false\}$ | Investment variable type; false = continuous (LP relaxation), true = integer (MILP master problem)|
| Distributed | $\{true, false\}$ | Whether to distribute subproblems to remote workers. When `true`, GenX will automatically launch the required worker processes. |
| NWorkers | $-1$ or $\in \mathbb{Z}_+$ | Number of Julia worker processes to use for parallel subproblem solving. Only used when `Distributed: true`. `-1` (the default) sizes the worker pool automatically; a value greater than 1 requests that many workers explicitly; `0` or `1` disables parallel execution. |
| ExpectFeasibleSubproblems | $\{true, false\}$ | # If true, skip feasibility cuts (assumes subproblems are always feasible); safe to leave false|
| RunTransportModel | $\{true, false\}$ | Only for DC-OPF expansion. Solve the transport relaxation first and reuse its cuts as a warm start. Requires `DC_OPF: 1`. |
| LPTransportHotstart | $\{true, false\}$ | Only with `RunTransportModel: true`. LP-relax the planning problem's integer/binary variables for the transport pass, then restore them and run it again. |
| LPDCOPFHotstart | $\{true, false\}$ | Only for DC-OPF expansion. LP-relax the planning problem's integer/binary variables for the DC-OPF pass, then restore them and run it again. |
| RegularizationPostHotstart | $\{true, false\}$ | If true, keep level-set regularization (`StabParam`) on for the final pass. If false, `StabParam` is forced to 0 once the hot-start passes are done. |

### Benders for DC-OPF with Transmission Expansion

When transmission expansion is combined with DC-OPF (see [DC-OPF and Transmission Expansion](@ref)),
the line-build decisions live in the planning problem, but the DC-OPF constraints can slow convergence. Fruther, the problem
can be infeasible for some early planning solutions, so the first iterations may produce poor cuts.

The last four settings above stage the solve to address this. GenX runs a sequence of `benders` passes
over the *same* planning problem, so cuts accumulate across passes:

1. **Transport pass** (`RunTransportModel: true`). The subproblems are built **without** the DC-OPF
   flow–angle constraints, i.e. as a transport model. Because the transport model is a relaxation
   of DC-OPF on the same system, the optimality cuts it generates are valid underestimators of the
   true DC-OPF recourse cost. They remain valid when DC-OPF is switched on, and the
   planning problem is carried over as-is.
2. **DC-OPF pass**. The subproblems gain the DC-OPF constraints and Benders continues against the
   warm-started planning problem.
3. **LP hot-starts** (`LPTransportHotstart`, `LPDCOPFHotstart`). Each of the above passes can be
   preceded by a pass in which the planning problem's integer and binary variables are relaxed. The
   LP relaxation is driven to convergence, generating cuts, and integrality is restored
   and the pass re-run against the accumulated cuts.
4. **Regularization** (`RegularizationPostHotstart`). In practice, level-set regularization (`StabParam > 0`)
   may help most in the early, cut-poor iterations and when the problem is an LP. By default GenX turns it off (`StabParam = 0`) once
   the hot-start passes are complete. Set `RegularizationPostHotstart: true` to keep it on throughout.


These ideas are outlined in the manuscript available [here](https://arxiv.org/abs/2603.29867).

A typical configuration:

```yaml
DC_OPF: 1                         # in genx_settings.yml
NetworkExpansion: 1               # in genx_settings.yml
DiscreteInvestments: 1            # in genx_settings.yml

# benders_settings.yml
RunTransportModel: true
LPTransportHotstart: true
LPDCOPFHotstart: true
RegularizationPostHotstart: false
StabParam: 0.5
ExpectFeasibleSubproblems: false
```


!!! warning "`IntegerInvestment` and the LP hot-starts are mutually exclusive"
    `IntegerInvestment: true` asks *MacroEnergySolvers* to run its own integer routine: it relaxes
    the planning problem's integer variables on entry to `benders` and restores them once the
    relaxation has converged. `LPTransportHotstart` / `LPDCOPFHotstart` do the same thing, at the
    level of a whole `benders` pass and give slightly more flexibility to the user. `IntegerInvestment = true` is reset to `false` in the DC_OPF case and the user must use the GenX settings flag in this case.
    GenX detects this combination, warns, and forces `IntegerInvestment: false`. If you want
    MacroEnergySolvers to own the integer relaxation instead, set both hot-start flags to `false`.

!!! note "`ExpectFeasibleSubproblems` set to `false` can require longer build times when hot starting with the transport model."
   Currently, MacroEnergySolvers with `ExpectFeasibleSubproblems=false` adds a slack variable that facilitates feasibility cuts. When hot-starting with the transport model, the slacks are added to the subproblems under the transport model, solved to optimality, and then DCOPF constraints are added to the subproblems. MacroEnergySolvers would throw an error if it were asked to resolve with the slacks already in place. Consequently, the subproblems are regenerated between each hot-starting step. To avoid this, the user can set `ExpectFeasibleSubproblems=true`, but it is possible that this results in infeasible solutions.

### Running Benders in Parallel

By default, GenX runs Benders with a single Julia process: all representative-period subproblems are solved sequentially on the main process. To enable parallel subproblem solving, set `Distributed: true` in `benders_settings.yml`:

```yaml
Distributed: true
```

GenX will then launch the worker processes for you before the Benders run begins, sizing the pool according to `NWorkers`. No changes to your run script are needed:

```julia
using GenX
using HiGHS

run_genx_case!("path/to/case", HiGHS.Optimizer)
```

#### Automatic worker sizing (`NWorkers: -1`, the default)

With `NWorkers: -1` you do not have to pick a worker count at all — GenX inspects the environment it is running in and sizes the pool itself:

| Environment | Detected via | Workers launched |
| :------------ | :-----------|:-----------|
| Slurm | `SLURM_NTASKS` is set | One worker per Slurm **task**, launched through `SlurmClusterManager.SlurmManager()`, each with `SLURM_CPUS_PER_TASK` Julia threads. Request `--ntasks=N` in your job script to get `N` workers. |
| LSF | `LSB_DJOB_NUMPROC` is set | `min(LSB_DJOB_NUMPROC ÷ cpus_per_task, n_subproblems)` workers, each with `cpus_per_task` Julia threads. |
| Local machine | neither variable is set | `min(n_subproblems, Sys.CPU_THREADS)` single-threaded workers. |

In every case the pool is capped at the number of subproblems (representative periods), since additional workers would sit idle; a warning is emitted if the allocation is larger than that. Each new worker has GenX loaded on it automatically, along with any optional solver package (currently Gurobi) already loaded in your main session.

> **Important (Slurm users):** request your parallelism with `--ntasks`, **not** with `--cpus-per-task`. GenX launches one worker per Slurm *task*, so `--cpus-per-task` has no effect on how many subproblems are solved in parallel — it only sets how many Julia threads each worker is given. An allocation of `--ntasks=1 --cpus-per-task=10` therefore produces a **single** worker (with 10 threads) and the subproblems are solved one after another, whereas `--ntasks=10 --cpus-per-task=1` produces the ten parallel workers you probably wanted:
>
> ```bash
> #SBATCH --ntasks=10          # 10 workers => 10 subproblems solved in parallel
> #SBATCH --cpus-per-task=1    # Julia threads per worker (not the worker count)
> ```
>
> Set `--ntasks` to the number of representative periods (or a divisor of it). Note that `--cpus-per-task` controls Julia threads only; solver thread counts are set separately in the `[solver_name]_benders_subprob_settings.yml` file.

#### Choosing the worker count yourself

Set `NWorkers` to a value greater than 1 to request a specific number of workers, overriding the automatic sizing:

```yaml
Distributed: true
NWorkers: 4
```

GenX tops the pool up to this number; if that many workers (or more) are already running, the existing ones are used as-is. Setting `NWorkers: 0` or `NWorkers: 1` disables parallel solving even when `Distributed: true`, and emits a warning.

The number of workers should generally match (or be a divisor of) the number of representative periods so that each worker receives a roughly equal share of subproblems.

You can also manage workers entirely by hand — for example when using a cluster scheduler GenX does not recognize — by adding them before calling `run_genx_case!`. GenX detects that workers are already running and skips the automatic launch:

```julia
using Distributed
addprocs(4)
@everywhere using GenX
using HiGHS

run_genx_case!("path/to/case", HiGHS.Optimizer)
```

> **Note:** Parallel execution is enabled automatically whenever `Distributed.nworkers() > 1` at the time `run_genx_case!` is called, regardless of the `Distributed` or `NWorkers` settings. The `Distributed` and `NWorkers` settings only control whether GenX launches workers on your behalf.

Note that the stabilization/regularization scheme used in MacroEnergySolvers.jl is turned on when StabParam is greater than zero. For the regularization scheme to work, the planning problem solver must use an interior point method without crossover. Stabilization is a process in Benders where the master problem can choose less extreme solutions that are on the interior of the feasible set (see [Pecci and Jenkins](https://ieeexplore.ieee.org/abstract/document/10829583)). A challenge of Benders is that, especially at early iterations, the master problem chooses solutions that result in high costs in the subproblems (e.g., at the first iteration, Benders typically chooses to build nothing in the planning level because it is trying to minimize cost without knowledge of the operations) which results in poor cuts. The stabilization scheme generally allows the master to choose solutions that are less extreme and can result in stronger cuts early on.


### Benders with Multi-Stage Planning

`Benders: 1` can be combined with `MultiStage: 1`, with either myopic or perfect foresight (`Myopic` in `multi_stage_settings.yml`, see [Multi-stage setup](@ref)). The settings work as in a single-stage run, with one `benders_settings.yml` and one pair of `[solver_name]_benders_*_settings.yml` files for the whole case. `ConvergenceTolerance` in `multi_stage_settings.yml` is not used, as it belongs to dual dynamic programming; the tolerance is `ConvTol`. Neither is `WriteIntermittentOutputs`.

**Myopic (`Myopic: 1`).** Each stage is solved as its own single-stage Benders problem: a planning problem over that stage's investment decisions and one operational subproblem per representative period. When a stage is solved, the end-of-stage capacities of the plan Benders reported become the existing capacities of the next stage, and its new and retired capacities feed the next stage's endogenous retirements. The subproblems receive the carried-over capacity through linking variables. `ConvTol`, `MaxIter` and `MaxCpuTime` apply to each stage separately. With `Distributed: true`, the worker pool is shared by all stages and sized for the stage with the fewest representative periods, since every worker must hold at least one subproblem.

Each stage is only solved to within `ConvTol`, and the next stage starts from that plan, so differences from a monolithic myopic run can build up across stages. A stage that does not converge does not stop the run: its plan is still carried forward, so GenX warns at that stage and again at the end of the run, listing the stages concerned, and `status.csv` for that stage is not `OPTIMAL`. Results for those stages and all later ones should not be relied on. A stage that ends without finding any feasible plan raises an error, since it leaves nothing to carry forward.

**Perfect foresight (`Myopic: 0`).** One Benders run solves all stages together, in place of dual dynamic programming. The planning problem holds the investment decisions of every stage, with each stage's starting capacities and capacity tracking tied to the previous stage's by constraints, the same links that dual dynamic programming enforces between its stage problems. Its variable names carry the stage, as in `p2_vCAP[1]`. There is one operational subproblem per representative period of every stage. Every stage's costs, in the planning problem and in its subproblems, are multiplied by the stage's discount factor and operating-cost multiplier, as in the dual dynamic programming objective, so Benders minimizes the same present-value cost over the whole horizon. `ThetaLB` therefore bounds each subproblem's discounted cost. `ConvTol`, `MaxIter` and `MaxCpuTime` apply to this single run, and its gap bounds the whole multi-stage problem. With `Distributed: true`, the worker pool is sized for the subproblems of all stages. The planning problem is about as large as all the stages' planning problems together, and the subproblems of every stage are held in memory at once.

In both modes, results are written to `results_benders/results_p$t`, followed by the usual multi-stage summary files in `results_benders`. Unlike single-stage Benders runs, each stage writes `costs.csv` and `costs_undiscounted.csv`, with the same rows and basis as a monolithic multi-stage run, instead of `planning_problem_costs.csv`. As in monolithic multi-stage runs, prices, time weights, energy revenue and charging costs are not written. In a perfect-foresight run every stage folder holds the convergence history and status of the single Benders run, and `stats_multi_stage.csv`, which records dual dynamic programming iterations, is not written.

The staged DC-OPF passes (`RunTransportModel`, `LPTransportHotstart`, `LPDCOPFHotstart`) are not available in multi-stage runs, and raise an error.

### Long-Duration Energy Storage (LDES) Feasibility Slacks

When the problem is decomposed in time, the inter-period linkage that couples the storage state-of-charge across representative periods is handled at the master level, while each subproblem only sees a single representative period. Given the storage boundary conditions passed down from the master, an individual subproblem can be infeasible which would break the generation of optimality cuts and force the algorithm to rely on feasibility cuts. To guarantee that every subproblem is always feasible (relatively complete recourse), GenX adds penalized slack variables to the LDES constraints via the `lds_slack!` function.

For each representative period `w`, `lds_slack!` introduces a non-negative slack variable and penalizes it in the objective with a large penalty (`100 × (Weights / H) × Voll`), so the slack is only ever used when a period would otherwise be infeasible. The companion function `vre_stor_lds_slack!` does the same for the long-duration storage constraints of the co-located VRE-storage module (`VS_LDS`).

Whether these slacks are added is controlled by the `LDES_Feasible` setting in `genx_settings.yml`:

| **Setting** | **Default** | **Behavior** |
| :------------ | :-----------|:-----------|
| `LDES_Feasible: 0` | Yes (default) | Slack variables **are** added to the LDES constraints (both the traditional LDES module and the VRE-storage module), guaranteeing subproblem feasibility. |
| `LDES_Feasible: 1` | | **No** slack variables are added to the LDES constraints in either the traditional LDES module or the VRE-storage module. |

In other words, the slacks are only introduced when `LDES_Feasible == 0` (the default). Setting `LDES_Feasible: 1` asserts that the LDES subproblems are always feasible without slacks and removes them entirely; this should only be used when you are confident the subproblems cannot become infeasible, since a genuinely infeasible subproblem will then stall the Benders algorithm rather than being absorbed by a penalized slack. Note that this behavior also applies outside Benders whenever representative periods are used (`REP_PERIOD > 1`) together with long-duration storage.

### Note on Convergence
How well Benders Decomposition solves a problem is dependent on many factors, and there are several ongoing research projects around the world to improve the performance of Benders Decomposition. There is no guarantee on the number of iterations it will take to reach a specific tolerance. Algorithm performance is driven by many things, and modeling decisions can strongly impact convergence speed. Generally speaking, Benders Decomposition may or may not outperform solving the monolithic problem, and it is generally best when the monolithic is becoming very slow or intractable to solve.