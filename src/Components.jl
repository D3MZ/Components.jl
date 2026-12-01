module Components

import Base: replace!

export Component, Runtime, register!, unregister!, replace!, reconfigure!, snapshot
public dependencyclosures, dependencyclosure, dependentclosure, dependencylayer, isdependencyindependent, topologicalorder, dependencychanges
public changedcomponents, affectedcomponents, activationorder, shutdownorder, lifecycleplan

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

# Dependency algebra

function dependencyclosures(dependencies::AbstractDict{K}) where K
    closures = Dict{K,Set{K}}()
    dependents = Dict{K,Vector{K}}()
    pending = Dict{K,Int}()

    for (component, required) in dependencies
        pending[component] = length(required)
        for dependency in required
            haskey(dependencies, dependency) || throw(KeyError(dependency))
            push!(get!(() -> K[], dependents, dependency), component)
        end
    end

    ready = K[component for (component, count) in pending if iszero(count)]
    while !isempty(ready)
        component = pop!(ready)
        closure = Set{K}((component,))
        foreach(dependency -> union!(closure, closures[dependency]), dependencies[component])
        closures[component] = closure
        for dependent in get(dependents, component, ())
            pending[dependent] -= 1
            iszero(pending[dependent]) && push!(ready, dependent)
        end
    end
    length(closures) == length(dependencies) || throw(ArgumentError("Dependency cycle"))
    closures
end

dependencyclosure(closures::AbstractDict{K}, selected) where K = ∪(Set{K}(), (closures[component] for component in selected)...)

dependentclosure(closures::AbstractDict{K}, selected::AbstractSet) where K = Set{K}(component for (component, closure) in closures if !isdisjoint(closure, selected))

dependencylayer(closures::AbstractDict{K}, cardinality) where K = Set{K}(component for (component, closure) in closures if length(closure) == cardinality)

isdependencyindependent(closures, firstcomponent, secondcomponent) = firstcomponent ∉ closures[secondcomponent] && secondcomponent ∉ closures[firstcomponent]

topologicalorder(closures) = sort(keys(closures); by=component -> (length(closures[component]), component))

function dependencychanges(previous, proposed)
    before, after = keys(previous), keys(proposed)
    symdiff(before, after) ∪ filter(component -> previous[component] ≠ proposed[component], before ∩ after)
end

changedcomponents(previous, proposed, replaced, unavailable) = unavailable ∪ replaced ∪ dependencychanges(previous, proposed)

affectedcomponents(closures, changed) = changed ∪ dependentclosure(closures, changed)

activationorder(order, affected) = filter(in(affected), order)

shutdownorder(order, affected, constructed) = reverse(activationorder(order, affected ∩ constructed))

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

    closures = dependencyclosures(dependencies)
    order = topologicalorder(closures)

    Configuration(components, providers, dependencies, closures, order, realms)
end

function lifecycleplan(previous::Configuration, proposed::Configuration, constructed, unavailable, replaced=())
    changed = changedcomponents(previous.dependencies, proposed.dependencies, replaced, unavailable)
    affected = affectedcomponents(proposed.closures, changed)
    (; affected, stop=shutdownorder(previous.order, affected, constructed), start=activationorder(proposed.order, affected))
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

lifecyclestatus(state::State) = get(Base.task_local_storage(), state, state.status)

function executelifecycle!(state::State, proposed::Configuration, plan)
    for key in plan.stop
        invokelatest(state.instances[key].shutdown)
        delete!(state.instances, key)
    end

    state.configuration = proposed

    for key in plan.start
        component = proposed.components[key]
        dependencies = map(dependency -> state.instances[dependency].value, proposed.dependencies[key])
        value, shutdown = invokelatest(component.start, dependencies...)

        state.generation += 1
        state.instances[key] = (; value, shutdown, generation=state.generation)

        all(contract -> value isa contract, component.provides) || throw(ArgumentError("Invalid contract: $key"))
    end
end

function reconcile!(state::State, proposed::Configuration, replaced=())
    plan = lifecycleplan(state.configuration, proposed, keys(state.instances), state.unavailable, replaced)
    union!(state.unavailable, plan.affected)
    state.status = :failed

    Base.task_local_storage(state, :changing) do
        executelifecycle!(state, proposed, plan)
    end

    setdiff!(state.unavailable, plan.affected)
    state.status = :ready
    state
end

function reconfigure!(runtime, additions=(); remove=())
    lock(runtime.state) do state
        status = lifecyclestatus(state)
        status ∈ (:ready, :failed) || throw(ArgumentError("Runtime is $status"))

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
        status = lifecyclestatus(state)
        status ∈ (:ready, :failed) || throw(ArgumentError("Runtime is $status"))
        key = resolve(state.configuration.providers, scope, contract, state.configuration.realms)
        key ∉ state.unavailable || throw(ArgumentError("Unavailable component: $key"))
        state.instances[key].value
    end
end

function Base.getindex(runtime::Runtime, contracts::Tuple{Vararg{Type}}, scope::Scope=())
    lock(runtime.state) do state
        map(contract -> runtime[contract, scope], contracts)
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
        (; status=lifecyclestatus(state), generation=state.generation, registered, constructed, active, unavailable, dependencies)
    end
end

function Base.close(runtime::Runtime)
    lock(runtime.state) do state
        lifecyclestatus(state) === :changing && throw(ArgumentError("Reentrant shutdown"))
        reconcile!(state, Configuration((), state.configuration.realms))
        state.status = :closed
    end
end

end
