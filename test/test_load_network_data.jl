module TestLoadNetworkData

using Test
using GenX
using DataFrames

# Line_Max_Reinforcement_MW is the deprecated name of Line_Max_Stage_Reinforcement_MW.
const NETWORK_CSV = joinpath(@__DIR__, "three_zones", "system", "Network.csv")
const NEW_COL = "Line_Max_Stage_Reinforcement_MW"
const OLD_COL = "Line_Max_Reinforcement_MW"

const SETUP = Dict{Any, Any}("ParameterScale" => 0,
    "DiscreteInvestments" => 0,
    "Trans_Loss_Segments" => 1,
    "DC_OPF" => 0,
    "NetworkExpansion" => 1,
    "MultiStage" => 0)

# Write a copy of the three-zone Network.csv with its header rewritten by `edit_header`.
function network_dir(edit_header)
    dir = mktempdir()
    lines = readlines(NETWORK_CSV; keep = true)
    lines[1] = edit_header(lines[1])
    write(joinpath(dir, "Network.csv"), join(lines))
    return dir
end

load_network(dir) = redirect_stdout(devnull) do
    inputs = Dict()
    GenX.load_network_data!(SETUP, dir, inputs)
    inputs
end

@testset "Line_Max_Stage_Reinforcement_MW" begin
    @test occursin(NEW_COL, readline(NETWORK_CSV))
    expected = load_network(dirname(NETWORK_CSV))
    @test expected["pMax_Line_Reinforcement"] == [2950.0, 2000.0]

    # The deprecated column name still loads, with a deprecation message.
    old_dir = network_dir(h -> replace(h, NEW_COL => OLD_COL))
    deprecated = @test_logs (:warn, r"Line_Max_Reinforcement_MW .*deprecated.*prefer Line_Max_Stage_Reinforcement_MW") match_mode=:any load_network(old_dir)
    @test deprecated["pMax_Line_Reinforcement"] == expected["pMax_Line_Reinforcement"]
    @test deprecated["EXPANSION_LINES"] == expected["EXPANSION_LINES"]

    # Both names at once is ambiguous and raises an error.
    both_dir = network_dir(h -> replace(h,
        NEW_COL => NEW_COL * "," * OLD_COL))
    # Duplicate the column's values so every row keeps the same number of fields.
    path = joinpath(both_dir, "Network.csv")
    lines = readlines(path)
    header = split(lines[1], ',')
    idx = findfirst(==(NEW_COL), header)
    for i in 2:length(lines)
        fields = split(lines[i], ',')
        insert!(fields, idx + 1, fields[idx])
        lines[i] = join(fields, ',')
    end
    write(path, join(lines, '\n') * '\n')
    @test_throws ErrorException load_network(both_dir)

    # Neither name: a clear error naming the file and the column when it is required.
    neither_dir = network_dir(h -> replace(h, NEW_COL => "Unrelated_Column"))
    err = try
        load_network(neither_dir)
        nothing
    catch e
        e
    end
    @test err isa ErrorException
    @test occursin("Network.csv", err.msg) && occursin(NEW_COL, err.msg) &&
          occursin(OLD_COL, err.msg)
    # ... and no error when NetworkExpansion = 0, which never reads the column.
    no_expansion = redirect_stdout(devnull) do
        inputs = Dict()
        GenX.load_network_data!(merge(SETUP, Dict("NetworkExpansion" => 0)),
            neither_dir, inputs)
        inputs
    end
    @test !haskey(no_expansion, "pMax_Line_Reinforcement")
end

@testset "rename_deprecated_column!" begin
    df() = DataFrame(Other = [1])
    # Neither column, not required: unchanged.
    @test names(GenX.rename_deprecated_column!(df(), "f.csv", :New, :Old)) == ["Other"]
    # Neither column, required: error names the file, preferred and deprecated columns.
    err = try
        GenX.rename_deprecated_column!(df(), "Operational_reserves.csv",
            :Reg_Req_Percent_Demand, :Reg_Req_Percent_Load; required = true)
        nothing
    catch e
        e
    end
    @test err isa ErrorException
    @test occursin("Operational_reserves.csv", err.msg) &&
          occursin("Reg_Req_Percent_Demand", err.msg) &&
          occursin("Reg_Req_Percent_Load", err.msg)
    # Preferred column alone, required: unchanged, no error.
    @test names(GenX.rename_deprecated_column!(DataFrame(New = [1]), "f.csv", :New, :Old;
        required = true)) == ["New"]
end

end # module TestLoadNetworkData
