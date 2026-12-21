# Time-domain reduction

Modeling grid operations for each hour of the year can be computationally expensive for models with many zones and resources. Rather than modeling and optimizing power grid operations at a high temporal resolution (e.g., hourly, over a full year) while evaluating new capacity investments, which can be computationally expensive for large-scale studies with several resources, it may be useful to consider a reduced temporal resolution to model annual grid operations. Time-domain reduction is often employed in capacity expansion models as a way to balance model spatial and temporal resolution as well as representation of dispatch, while ensuring reasonable computational times. Such a time-domain reduction is often employed in capacity expansion models as a way to balance model spatial and temporal resolution as well as representation of dispatch, while ensuring reasonable computational times. GenX allows the option of performing time-domain reduction on the user supplied time-series input data to produce a representative time series at the desired level of temporal resolution. The time-domain reduction method provided allows the user to automate these features while specifying the various parameters of the time-domain reduction 'clustering' algorithm to be used in formulating the resulting optimization model. The below table summarizes the list of parameters to be specified by the user to perform the time domain reduction implemented in GenX. These parameters are passed to GenX via the YAML file `time_domain_reduction_settings.yml`.

It's also possible for GenX perform clustering separately from the optimization task. Check out the [Running a case with Time Domain Reduction](@ref) section for more information. 

**Structure of the time\_domain\_reduction.yml file**

|**Key** | **Description**|
| :------------ | :-----------|
|Timesteps\_per\_period | The number of timesteps (e.g., hours) in each representative period (i.e. 168 for weeks, 24 for days, 72 for three-day periods, etc).|
|UseExtremePeriods | 1 = Include outliers (by performance or demand/resource extreme) as their own representative extreme periods. This setting automatically includes periods based on criteria outlined in the dictionary `ExtremePeriods`. Extreme periods can be selected based on following criteria applied to demand profiles or solar and wind capacity factors profiles, at either the zonal or system level. A) absolute (timestep with min/max value) statistic (minimum, maximum) and B) integral (period with min/max summed value) statistic (minimum, maximum). For example, the user could want the hour with the most demand across the whole system to be included among the extreme periods. They would select Demand, System, Absolute, and Max.|
||0 = Do not include extreme periods.|
|ExtremePeriods | If **UseExtremePeriods = 1**, use this dictionary to select which types of extreme periods to use. Select by profile type (Demand, PV, or Wind), geography (Zone or System), grouping by timestep or by period (Absolute or Integral), and statistic (Maximum or Minimum).|
|ClusterMethod |Either `kmeans` or `kmedoids`, the method used to cluster periods and determine each time step's representative period.|
|ScalingMethod |Either `N` or `S`, the decision to normalize ([0,1]) or standardize (mean 0, variance 1) the input data prior to clustering.|
|MinPeriods |The minimum number of representative periods used to represent the input data. If using UseExtremePeriods, this must be greater or equal to the number of selected extreme periods. If `IterativelyAddPeriods` is off, this will be the total number of representative periods.|
|MaxPeriods| The maximum number of representative periods - both clustered and extreme - that may be used to represent the input data.|
|IterativelyAddPeriods |1 = Add representative periods until the error threshold between input data and represented data is met or the maximum number of representative periods is reached.|
||0 = Use only the minimum number of representative periods. This minimum value includes the selected extreme periods if `UseExtremePeriods` is on.|
|Threshold |Iterative period addition will end if the period farthest from its representative period (as measured using Euclidean distance) is within this percentage of the total possible error (for normalization) or 95% of the total possible error (± 2 σ for standardization). E.g., for a threshold of 0.01, each period must be within 1% of the spread of possible error before the clustering iterations will terminate (or until the maximum is reached).|
|IterateMethod | Either ‘cluster' (Default) or ‘extreme', whether to increment the number of clusters to the kmeans/kmedoids method or to set aside the worst-fitting periods as a new extreme periods.|
|nReps |Default = 200, the number of kmeans/kmedoids repetitions at the same setting.|
|DemandWeight| Default = 1, a multiplier on demand columns to optionally prioritize better fits for demand profiles over resource capacity factor or fuel price profiles.|
|WeightTotal |Default = 8760, the sum to which the relative weights of representative periods will be scaled.|
|ClusterFuelPrices| Either 1 or 0, whether or not to use the fuel price time series in `Fuels_data.csv` in the clustering process. If 'no', this function will still write `Fuels_data.csv` in the TimeDomainReductionFolder with reshaped fuel prices based on the number and size of the representative periods but will not use the fuel price time series for selection of representative periods.|
|ClusterMarketPrices| Default = 0. Only used if `Markets = 1` in `genx_settings.yml`. Either 1 or 0, whether or not to use the market buy and sell price time series of the market zones in `Market_price.csv` in the clustering process. In both cases, `Market_price.csv` and `Market_emissions.csv` are written to the TimeDomainReductionFolder using the original market time series of each representative period.|

## Detecting changes to the inputs

When GenX performs time domain reduction, it records a SHA-256 hash of each input the clustering reads in `tdr_input_hashes.yml`, in the `TimeDomainReductionFolder`:

- `time_domain_reduction_settings.yml`
- the time series in the system folder: `Demand_data.csv` (or `Load_data.csv`), `Generators_variability.csv` and `Fuels_data.csv`, and, if present, `Vre_and_stor_solar_variability.csv`, `Vre_and_stor_wind_variability.csv`, `Hourly_matching_requirement.csv`, `Market_price.csv` and `Market_emissions.csv`

On later runs, GenX decides whether to reuse the time domain reduced files:

- If the `TimeDomainReductionFolder` does not exist, or lacks the reduced `Demand_data.csv`, `Generators_variability.csv` or `Fuels_data.csv`, GenX performs time domain reduction.
- If the folder exists but has no `tdr_input_hashes.yml`, for example because it was created by an earlier version of GenX, GenX performs time domain reduction again.
- If the folder and `tdr_input_hashes.yml` exist, GenX compares the recorded hashes with the current inputs:
  - If every hash matches, GenX reuses the time domain reduced files.
  - If an input was changed, added or removed, GenX prints which inputs changed and performs time domain reduction again, overwriting the files in the folder.

In a multi-stage case, the inputs of every stage are checked, and a change to any stage clusters the time series again.

This check is automatic and needs no settings. To force time domain reduction to run again, delete the `TimeDomainReductionFolder`.

Other inputs, such as the resource files and `genx_settings.yml`, are not checked. If you change a setting that changes which reduced files are needed, such as enabling `HourlyMatchingRequirement` or `Markets`, delete the `TimeDomainReductionFolder` before running the case.
