module Components

import Base: replace!

export Component, Runtime, register!, unregister!, replace!, reconfigure!, snapshot

const Scope = Tuple{Vararg{Symbol}}
const Key = Tuple{Scope,Symbol}
const Binding = Tuple{Union{Scope,Symbol},Type}
const RealmMap = Dict{Tuple{Scope,Type},Union{Scope,Symbol}}

struct Component{F}
    name::Symbol
    scope::Scope
    provides::Tuple{Vararg{Type}}
    requires::Tuple{Vararg{Type}}
    start::F
end

Component(start, name::Symbol; scope=(), provides=(), requires=()) = Component(name, scope, provides, requires, start)

realmkey(realms, scope, contract) = (get(realms, (scope, contract), scope), contract)

resolve(providers, scope::Tuple{}, contract, realms) = providers[realmkey(realms, scope, contract)]

function resolve(providers, scope::Scope, contract, realms)
    get(providers, realmkey(realms, scope, contract)) do
        (scope, contract) ∉ keys(realms) || throw(KeyError((scope, contract)))
        resolve(providers, Base.front(scope), contract, realms)
    end
end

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
    realms::RealmMap
end

function Configuration(declarations, realms=RealmMap())
    entries = [(component.scope, component.name) => component for component in declarations]
    allunique(first.(entries)) || throw(ArgumentError("Duplicate components"))

    components = Dict{Key,Component}(entries)
    bindings = [realmkey(realms, component.scope, contract) => key for (key, component) in components for contract in component.provides]
    allunique(first.(bindings)) || throw(ArgumentError("Duplicate providers"))

    providers = Dict{Binding,Key}(bindings)
    dependencies = Dict(key => Key[resolve(providers, component.scope, contract, realms) for contract in component.requires] for (key, component) in components)

    closures = Dict{Key,Set{Key}}()
    foreach(key -> closure!(closures, dependencies, key), keys(components))

    order = sort(keys(components); by=key -> (length(closures[key]), key))

    Configuration(components, providers, dependencies, closures, order, realms)
end

mutable struct State
    configuration::Configuration
    instances::Dict{Key,NamedTuple}
    generation::Int
    status::Symbol
    unavailable::Set{Key}
end

struct Runtime
    state::Base.Lockable{State,ReentrantLock}
end

function Runtime(; isolated=(), realms=())
    mapping = merge(RealmMap(binding => first(binding) for binding in isolated), RealmMap(realms))
    Runtime(Base.Lockable(State(Configuration((), mapping), Dict{Key,NamedTuple}(), 0, :ready, Set{Key}())))
end

function reconcile!(state::State, proposed::Configuration, replaced=())
    previous = state.configuration
    before, after = keys(previous.components), keys(proposed.components)

    changed = state.unavailable ∪ Set{Key}(replaced) ∪ symdiff(before, after) ∪ filter(key -> previous.dependencies[key] ≠ proposed.dependencies[key], before ∩ after)

    affected = changed ∪ Set(key for (key, closure) in proposed.closures if !isdisjoint(closure, changed))

    stop = filter(in(affected ∩ keys(state.instances)), reverse(previous.order))
    start = filter(in(affected), proposed.order)

    state.status = :changing

    try
        for key in stop
            invokelatest(state.instances[key].shutdown)
            delete!(state.instances, key)
        end

        state.configuration = proposed

        for key in start
            component = proposed.components[key]
            dependencies = map(dependency -> state.instances[dependency].value, proposed.dependencies[key])
            value, shutdown = invokelatest(component.start, dependencies...)

            state.generation += 1
            state.instances[key] = (; value, shutdown, generation=state.generation)

            all(contract -> value isa contract, component.provides) || throw(ArgumentError("Invalid contract: $key"))
        end
    catch
        union!(state.unavailable, affected)
        state.status = :failed
        rethrow()
    end

    empty!(state.unavailable)
    state.status = :ready
    state
end

function reconfigure!(runtime, additions=(); remove=())
    lock(runtime.state) do state
        state.status ∈ (:ready, :failed) || throw(ArgumentError("Runtime is $(state.status)"))

        components = state.configuration.components
        removed = Set{Key}(remove)
        removed ⊆ keys(components) || throw(ArgumentError("Unknown components"))

        remaining = (components[key] for key in setdiff(keys(components), removed))
        reconcile!(state, Configuration(Iterators.flatten((remaining, additions)), state.configuration.realms), removed)
    end

    runtime
end

register!(runtime::Runtime, components::Component...) = reconfigure!(runtime, components)
unregister!(runtime::Runtime, name::Symbol; scope=()) = reconfigure!(runtime; remove=((scope, name),))
replace!(runtime::Runtime, component::Component) = reconfigure!(runtime, (component,); remove=((component.scope, component.name),))

function Base.getindex(runtime::Runtime, contract::Type, scope::Scope=())
    lock(runtime.state) do state
        state.status ∈ (:ready, :failed) || throw(ArgumentError("Runtime is $(state.status)"))
        key = resolve(state.configuration.providers, scope, contract, state.configuration.realms)
        key ∉ state.unavailable || throw(ArgumentError("Unavailable component: $key"))
        state.instances[key].value
    end
end

function snapshot(runtime::Runtime)
    lock(runtime.state) do state
        order = state.configuration.order
        registered = Tuple(order)
        constructed = Tuple(filter(in(keys(state.instances)), order))
        active = Tuple(filter(in(setdiff(keys(state.instances), state.unavailable)), order))
        unavailable = Tuple(sort!(collect(state.unavailable)))
        dependencies = Tuple(key => Tuple(state.configuration.dependencies[key]) for key in order)
        (; status=state.status, generation=state.generation, registered, constructed, active, unavailable, dependencies)
    end
end

function Base.close(runtime::Runtime)
    lock(runtime.state) do state
        state.status === :changing && throw(ArgumentError("Reentrant shutdown"))
        reconcile!(state, Configuration((), state.configuration.realms))
        state.status = :closed
    end
end

end
