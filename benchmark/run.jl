using Components, BenchmarkTools, Statistics

function baselinedependencyclosure!(closures::AbstractDict{K,Set{K}}, dependencies, component, path=()) where K
    component ∉ path || throw(ArgumentError("Dependency cycle: $component"))

    get!(closures, component) do
        ∪(Set{K}((component,)), (baselinedependencyclosure!(closures, dependencies, dependency, (path..., component)) for dependency in dependencies[component])...)
    end
end

function baselinedependencyclosures(dependencies::AbstractDict{K}) where K
    closures = Dict{K,Set{K}}()
    foreach(component -> baselinedependencyclosure!(closures, dependencies, component), keys(dependencies))
    closures
end


function dependencyfixture(n, graph)
    names = [((), Symbol("component", string(i))) for i in 1:n]
    Dict{Components.Key,Vector{Components.Key}}(name => Components.Key[names[j] for j in graph(i)] for (i, name) in enumerate(names))
end

function measure(callback, dependencies, expected, samples)
    @assert callback(dependencies) == expected
    benchmark = @benchmarkable $callback($dependencies) evals=1 samples=samples seconds=600 gctrial=false gcsample=false
    trial = BenchmarkTools.run(benchmark)
    @assert length(trial.times) == samples
    @assert callback(dependencies) == expected
    (; median_ns=median(trial.times), bytes=trial.memory, allocs=trial.allocs, samples)
end

graphs = (
    ("chain", i -> max(1, i - 1):(i - 1)),
    ("overlapping dependencies", i -> max(1, i - 2):(i - 1)),
    ("star", i -> i == 1 ? (1:0) : (1:1)),
    ("independent", i -> 1:0),
)

println("GRAPH_COMPARISON | graph | vertices | old ns | new ns | speedup | old bytes | new bytes | old allocs | new allocs")
for (label, graph) in graphs, n in (8, 64, 512)
    dependencies = dependencyfixture(n, graph)
    expected = baselinedependencyclosures(dependencies)
    samples = n == 512 ? 32 : 128
    previous = measure(baselinedependencyclosures, dependencies, expected, samples)
    candidate = measure(Components.dependencyclosures, dependencies, expected, samples)
    println("GRAPH_COMPARISON | ", join((label, n, previous.median_ns, candidate.median_ns, previous.median_ns / candidate.median_ns, previous.bytes, candidate.bytes, previous.allocs, candidate.allocs), " | "))
end
