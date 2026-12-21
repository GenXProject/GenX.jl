# Three Zones with Asymmetric Transmission

**Three Zones with Asymmetric Transmission** is the [Three Zones](../1_three_zones/README.md) example (Massachusetts, Connecticut and Maine) with transmission lines whose capacity, and optionally loss, depends on the direction of flow.

In `system/Network.csv`, each line's forward direction is from `Start_Zone` to `End_Zone`. Two optional columns describe the reverse direction (from `End_Zone` to `Start_Zone`):

- `Line_Max_Flow_Reverse_MW`: the line's capacity in the reverse direction.
- `Line_Loss_Percentage_Reverse`: the loss percentage for flows in the reverse direction. Only used with linear losses (`Trans_Loss_Segments: 1`).

A blank cell, or a missing column, means the reverse value is the same as the forward value (`Line_Max_Flow_MW` or `Line_Loss_Percentage`). In this example:

| Line | Forward (MW) | Reverse (MW) | Forward loss | Reverse loss |
|---|---|---|---|---|
| 1: MA to CT | 2950 | 1500 (CT to MA) | 1.23% | blank, so 1.23% |
| 2: MA to ME | 2000 | 2500 (ME to MA) | 1.97% | 2.5% |

Transmission expansion is symmetric: each MW added with `Line_Max_Stage_Reinforcement_MW` and `Line_Reinforcement_Cost_per_MWyr` increases the capacity by 1 MW in both directions and is paid for once. The difference between the two directions therefore stays the same after expansion.

To run the model, first navigate to the example directory:

- Using a Julia REPL:

```bash
$ julia
julia> cd("example_systems/14_three_zones_w_asymmetric_transmission/")
```

- Using a terminal or command prompt:
```bash
$ cd example_systems/14_three_zones_w_asymmetric_transmission/
```

The settings in `settings/genx_settings.yml` are the same as in the Three Zones example: the solver `HiGHS`, time domain reduced input data (`TimeDomainReduction: 1`), linear transmission losses (`Trans_Loss_Segments: 1`), transmission expansion (`NetworkExpansion: 1`) and a minimum capacity requirement policy (`MinCapReq: 1`).

Run the model with the `Run.jl` script in the example directory:

- Using a Julia REPL (recommended)
```julia
julia> include("Run.jl")
```
- Using a terminal or command prompt:
```bash
$ julia Run.jl
```

Once the model has completed, results will write to the `results` directory. Flows in `flow.csv` are positive in the forward direction and negative in the reverse direction.
