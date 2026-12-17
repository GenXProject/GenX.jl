module TestMethodOfMorris

using Test

include(joinpath(@__DIR__, "utilities.jl"))

test_path = "method_of_morris"

# Define test inputs
genx_setup = Dict("ParameterScale" => 1,
    "UCommit" => 0,
    "StorageLosses" => 1,
    "Trans_Loss_Segments" => 1,
    "MethodofMorris" => 1)
settings = GenX.default_settings()
merge!(settings, genx_setup)

# Run the case, then the Method of Morris with a fixed seed (random = false)
outdir = mktempdir()
redirect_stdout(devnull) do
    EP, inputs, OPTIMIZER = run_genx_case_testing(test_path, genx_setup)
    GenX.morris(EP, test_path, settings, inputs, outdir, OPTIMIZER; random = false)
end

morris_out = joinpath(outdir, "morris.csv")
morris_true = joinpath(test_path, "morris_true.csv")

# Set GENX_MORRIS_REGENERATE=1 to overwrite the reference results
if get(ENV, "GENX_MORRIS_REGENERATE", "0") == "1"
    cp(morris_out, morris_true; force = true)
end

df_test = CSV.read(morris_out, DataFrame)
df_true = CSV.read(morris_true, DataFrame)

@test names(df_test) == names(df_true)
@test size(df_test) == size(df_true)

# The input columns are copied through unchanged
input_cols = setdiff(names(df_true), ["mean", "variance"])
@test isequal(df_test[!, input_cols], df_true[!, input_cols])

# Every group moves at least twice along the trajectories, so no variance is NaN
@test !any(isnan, df_test.mean)
@test !any(isnan, df_test.variance)

# mean and variance come from differences of LP objectives solved with an
# interior-point method: compare element by element with a solver-level relative
# tolerance, plus an absolute one for groups whose true effect is zero
# (solar and wind here, which come out as ~1e-13 numerical noise)
@test all(isapprox.(df_test.mean, df_true.mean; rtol = 1e-3, atol = 1e-6))
@test all(isapprox.(df_test.variance, df_true.variance; rtol = 1e-3, atol = 1e-8))

end # module TestMethodOfMorris
