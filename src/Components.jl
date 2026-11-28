module Components

import Base: replace!

export Component, Runtime, register!, unregister!, replace!

const Scope = Tuple{Vararg{Symbol}}
const Key = Tuple{Scope,Symbol}
const Binding = Tuple{Scope,Type}

struct Component{F}
    name::Symbol
    scope::Scope
    provides::Tuple{Vararg{Type}}
    requires::Tuple{Vararg{Type}}
    start::F
end

Component(start, name::Symbol; scope=(), provides=(), requires=()) = Component(name, scope, provides, requires, start)

resolve(providers, scope::Tuple{}, contract) = providers[(scope, contract)]
resolve(providers, scope::Scope, contract) = get(() -> resolve(providers, Base.front(scope), contract), providers, (scope, contract))

function closure!(closures, dependencies, key, path=())
    key ∉ path || throw(ArgumentError("Dependency cycle: $key"))

    get!(closures, key) do
        ∪(Set{Key}((key,)), (closure!(closures, dependencies, dependency, (path..., key)) for dependency in dependencies[key])...)
    end
end

struct Configuration
    components::Dict{Key,Component}
    providers::Dict{Binding,Key}
    dependencies::Dict{Key,Vector{Key}}
    closures::Dict{Key,Set{Key}}
    order::Vector{Key}
end

function Configuration(declarations)
    entries = [(component.scope, component.name) => component for component in declarations]
    allunique(first.(entries)) || throw(ArgumentError("Duplicate components"))

    components = Dict{Key,Component}(entries)
    bindings = [(component.scope, contract) => key for (key, component) in components for contract in component.provides]
    allunique(first.(bindings)) || throw(ArgumentError("Duplicate providers"))

    providers = Dict{Binding,Key}(bindings)
    dependencies = Dict(key => Key[resolve(providers, component.scope, contract) for contract in component.requires] for (key, component) in components)

    closures = Dict{Key,Set{Key}}()
    foreach(key -> closure!(closures, dependencies, key), keys(components))

    order = sort!(collect(keys(components)); by=key -> (length(closures[key]), key))

    Configuration(components, providers, dependencies, closures, order)
end

mutable struct Runtime
    configuration::Configuration
    instances::Dict{Key,NamedTuple}
    generation::Int
    gate::ReentrantLock
    status::Symbol
end

Runtime() = Runtime(Configuration(()), Dict{Key,NamedTuple}(), 0, ReentrantLock(), :ready)

function reconcile!(runtime, proposed, replaced=())
    previous = runtime.configuration
    before, after = keys(previous.components), keys(proposed.components)

    changed = Set{Key}(replaced) ∪ symdiff(before, after) ∪ filter(key -> previous.dependencies[key] ≠ proposed.dependencies[key], before ∩ after)

    affected = changed ∪ Set(key for (key, closure) in proposed.closures if !isdisjoint(closure, changed))

    stop = filter(in(affected ∩ keys(runtime.instances)), reverse(previous.order))
    start = filter(in(affected), proposed.order)

    runtime.status = :changing

    try
        for key in stop
            runtime.instances[key].shutdown()
            delete!(runtime.instances, key)
        end

        runtime.configuration = proposed

        for key in start
            component = proposed.components[key]
            dependencies = getproperty.(getindex.(Ref(runtime.instances), proposed.dependencies[key]), :value)
            value, shutdown = component.start(dependencies...)

            runtime.generation += 1
            runtime.instances[key] = (; value, shutdown, generation=runtime.generation)

            all(contract -> value isa contract, component.provides) || throw(ArgumentError("Invalid contract: $key"))
        end
    catch
        runtime.status = :failed
        rethrow()
    end

    runtime.status = :ready
    runtime
end

function reconfigure!(runtime, additions=(); remove=())
    lock(runtime.gate) do
        runtime.status === :ready || throw(ArgumentError("Runtime is $(runtime.status)"))

        components = runtime.configuration.components
        removed = Set{Key}(remove)

        removed ⊆ keys(components) || throw(ArgumentError("Unknown components"))

        remaining = (components[key] for key in setdiff(keys(components), removed))

        reconcile!(runtime, Configuration(Iterators.flatten((remaining, additions))), removed)
    end
end

register!(runtime::Runtime, components::Component...) = reconfigure!(runtime, components)
unregister!(runtime::Runtime, name::Symbol; scope=()) = reconfigure!(runtime; remove=((scope, name),))
replace!(runtime::Runtime, component::Component) = reconfigure!(runtime, (component,); remove=((component.scope, component.name),))

function Base.getindex(runtime::Runtime, contract::Type, scope::Scope=())
    lock(runtime.gate) do
        runtime.status === :ready || throw(ArgumentError("Runtime is $(runtime.status)"))
        runtime.instances[resolve(runtime.configuration.providers, scope, contract)].value
    end
end

function Base.close(runtime::Runtime)
    lock(runtime.gate) do
        runtime.status === :changing && throw(ArgumentError("Reentrant shutdown"))
        reconcile!(runtime, Configuration(()))
        runtime.status = :closed
    end
end

end
