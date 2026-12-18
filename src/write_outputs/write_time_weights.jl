function write_time_weights(path::AbstractString, inputs::Dict)
    T = inputs["T"]     # Number of time steps (hours)
    # Save array of weights for each time period (when using time sampling)
    dfTimeWeights = DataFrame(Time = 1:T, Weight = inputs["omega"])
    write_table(path, "time_weights", dfTimeWeights)
end
