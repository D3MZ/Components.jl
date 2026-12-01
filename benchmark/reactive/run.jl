using Components, BenchmarkTools, Statistics

module Baseline
end
const BASE = "a5b243134bb0176bcbb7ebd37eab3226c491db9e"
const ROOT = normpath(joinpath(@__DIR__, "..", ".."))
Base.include_string(Baseline, read(`git -C $ROOT show $BASE:src/Components.jl`, String), "baseline/Components.jl")
const Previous = Baseline.Components

function declarations(api, n, graph)
    map(1:n) do index
        api.Component((dependencies...) -> (Val(index), Returns(nothing)), Symbol("component", string(index)); provides=(Val{index},), requires=Tuple(Val{j} for j in graph(index)))
    end
end

function fullcycle(api, components)
    runtime = api.Runtime()
    api.register!(runtime, components...)
    count = length(api.snapshot(runtime).active)
    close(runtime)
    count
end

function replacement(api, runtime, component)
    api.replace!(runtime, component)
    runtime[Val{1}] isa Val{1}
end

function measure(callback, expected, samples)
    @assert callback() == expected
    benchmark = @benchmarkable $callback() evals=1 samples=samples seconds=600 gctrial=false gcsample=false
    trial = BenchmarkTools.run(benchmark)
    @assert length(trial.times) == samples
    @assert callback() == expected
    (; median_ns=median(trial.times), bytes=trial.memory, allocs=trial.allocs)
end

function compare(label, baseline, candidate, expected, samples)
    before = measure(baseline, expected, samples)
    after = measure(candidate, expected, samples)
    println("REACTIVE_BENCHMARK | ", join((label, before.median_ns, after.median_ns, before.median_ns / after.median_ns, before.bytes, after.bytes, before.allocs, after.allocs), " | "))
end

graphs = (
    ("chain", i -> max(1, i - 1):(i - 1)),
    ("overlap", i -> max(1, i - 2):(i - 1)),
    ("independent", i -> 1:0),
    ("star", i -> i == 1 ? (1:0) : (1:1)),
)

println("REACTIVE_BENCHMARK | operation | old ns | new ns | speedup | old bytes | new bytes | old allocs | new allocs")
for (label, graph) in graphs, n in (8, 64, 256)
    old = declarations(Previous, n, graph)
    new = declarations(Components, n, graph)
    samples = n == 256 ? 16 : 64
    compare("startup + shutdown $label $n", () -> fullcycle(Previous, old), () -> fullcycle(Components, new), n, samples)
    oldruntime, newruntime = Previous.Runtime(), Runtime()
    Previous.register!(oldruntime, old...)
    register!(newruntime, new...)
    compare("replace root $label $n", () -> replacement(Previous, oldruntime, first(old)), () -> replacement(Components, newruntime, first(new)), true, samples)
    close(oldruntime)
    close(newruntime)
end

function deferredcycle(components)
    runtime = Runtime(; deferred=true)
    register!(runtime, components[2:end]...)
    @assert length(snapshot(runtime).waiting) == length(components) - 1
    register!(runtime, first(components))
    active = length(snapshot(runtime).active)
    unregister!(runtime, first(components).name)
    @assert length(snapshot(runtime).waiting) == length(components) - 1
    close(runtime)
    active
end
for n in (8, 64, 256)
    components = declarations(Components, n, i -> max(1, i - 1):(i - 1))
    result = measure(() -> deferredcycle(components), n, 32)
    println("REACTIVE_ONLY | deferred activate + withdraw | ", join((n, result.median_ns, result.bytes, result.allocs), " | "))
end

stageone() = (1, Returns(nothing))
stagetwo(value) = (value + 1, Returns(nothing))
stagethree(value) = (value + 1, Returns(nothing))

function manual()
    a, undoone = stageone()
    b, undotwo = stagetwo(a)
    c, undothree = stagethree(b)
    c, () -> (undothree(); undotwo(); undoone())
end
const STAGED = staged(stageone, stagetwo, stagethree)
function stagecycle(start)
    value, shutdown = start()
    shutdown()
    value
end
compare("three-stage successful initialize + shutdown", () -> stagecycle(manual), () -> stagecycle(STAGED), 3, 1000)
