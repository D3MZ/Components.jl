module Components

import Base: replace!

export Component, Runtime, register!, unregister!, replace!, reconfigure!, snapshot, staged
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

findprovider(providers, scope::Tuple{}, contract, realms) = get(providers, realmkey(realms, scope, contract), nothing)

function findprovider(providers, scope::Scope, contract, realms)
    get(providers, realmkey(realms, scope, contract)) do
        (scope, contract) ∈ keys(realms) ? nothing : findprovider(providers, Base.front(scope), contract, realms)
    end
end

resolve(providers, scope, contract, realms) = @something findprovider(providers, scope, contract, realms) throw(KeyError((scope, contract)))

# Dependency algebra

function dependencyclosure!(closures::AbstractDict{K,Set{K}}, dependencies, component, path=()) where K
    component ∉ path || throw(ArgumentError("Dependency cycle: $component"))

    get!(closures, component) do
        ∪(Set{K}((component,)), (dependencyclosure!(closures, dependencies, dependency, (path..., component)) for dependency in dependencies[component])...)
    end
end

function dependencyclosures(dependencies::AbstractDict{K}) where K
    closures = Dict{K,Set{K}}()
    foreach(component -> dependencyclosure!(closures, dependencies, component), keys(dependencies))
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

function dependencyplan(dependencies::AbstractDict{K}, blocked::AbstractSet{K}) where K
    dependents = Dict{K,Vector{K}}()
    pending = Dict{K,Int}()
    depth = Dict{K,Int}()
    for (component, required) in dependencies
        pending[component] = length(required) + (component ∈ blocked)
        depth[component] = 1
        for dependency in required
            push!(get!(() -> K[], dependents, dependency), component)
        end
    end

    ready = K[component for (component, count) in pending if iszero(count)]
    order = K[]
    while !isempty(ready)
        component = pop!(ready)
        push!(order, component)
        for dependent in get(dependents, component, ())
            depth[dependent] = max(depth[dependent], depth[component] + 1)
            pending[dependent] -= 1
            iszero(pending[dependent]) && push!(ready, dependent)
        end
    end
    sort!(order; by=component -> (depth[component], component))
    (; dependents, order, waiting=setdiff(keys(dependencies), order))
end

function affectedby(dependents::AbstractDict{K}, changed) where K
    affected = Set{K}(changed)
    pending = collect(affected)
    while !isempty(pending)
        for dependent in get(dependents, pop!(pending), ())
            dependent ∈ affected && continue
            push!(affected, dependent)
            push!(pending, dependent)
        end
    end
    affected
end

validatewaiting(::typeof(resolve), waiting) = isempty(waiting) || throw(ArgumentError("Dependency cycle"))
validatewaiting(::typeof(findprovider), waiting) = nothing

struct Configuration
    components::Dict{Key,Component}
    providers::Dict{Binding,Key}
    dependencies::Dict{Key,Vector{Key}}
    dependents::Dict{Key,Vector{Key}}
    order::Vector{Key}
    waiting::Set{Key}
    realms::RealmMap
end

function Configuration(declarations, realms=RealmMap(), resolution=resolve)
    entries = [(component.scope, component.name) => component for component in declarations]
    allunique(first.(entries)) || throw(ArgumentError("Duplicate components"))

    components = Dict{Key,Component}(entries)
    bindings = [realmkey(realms, component.scope, contract) => key for (key, component) in components for contract in component.provides]
    allunique(first.(bindings)) || throw(ArgumentError("Duplicate providers"))

    providers = Dict{Binding,Key}(bindings)
    dependencies = Dict{Key,Vector{Key}}()
    blocked = Set{Key}()
    for (key, component) in components
        required = map(contract -> resolution(providers, component.scope, contract, realms), component.requires)
        dependencies[key] = Key[provider for provider in required if !isnothing(provider)]
        any(isnothing, required) && push!(blocked, key)
    end

    (; dependents, order, waiting) = dependencyplan(dependencies, blocked)
    validatewaiting(resolution, waiting)
    Configuration(components, providers, dependencies, dependents, order, waiting, realms)
end

function lifecycleplan(previous::Configuration, proposed::Configuration, constructed, unavailable, replaced=())
    changed = changedcomponents(previous.dependencies, proposed.dependencies, replaced, unavailable) ∪ symdiff(previous.waiting, proposed.waiting)
    affected = affectedby(proposed.dependents, changed)
    (; affected, stop=shutdownorder(previous.order, affected, constructed), start=activationorder(proposed.order, affected))
end

function recoverstages!(inverses)
    while !isempty(inverses)
        invokelatest(last(inverses))
        pop!(inverses)
    end
    nothing
end

function landstage!(inverses, stage, arguments...)
    value, inverse = invokelatest(stage, arguments...)
    push!(inverses, inverse)
    value
end

function staged(firststage, stages...)
    function initialize(dependencies...)
        inverses = sizehint!(Any[], 1 + length(stages))
        try
            value = landstage!(inverses, firststage, dependencies...)
            value = foldl((current, stage) -> landstage!(inverses, stage, current), stages; init=value)
            value, () -> recoverstages!(inverses)
        catch exception
            try
                recoverstages!(inverses)
            catch recovery
                throw(CompositeException(Any[exception, recovery]))
            end
            rethrow()
        end
    end
end

mutable struct State
    configuration::Configuration
    instances::Dict{Key,NamedTuple}
    generation::Int
    status::Symbol
    unavailable::Set{Key}
end

struct Runtime{F}
    state::Base.Lockable{State,ReentrantLock}
    resolution::F
end

function Runtime(; isolated=(), realms=(), deferred=false)
    mapping = merge(RealmMap(binding => first(binding) for binding in isolated), RealmMap(realms))
    resolution = deferred ? findprovider : resolve
    Runtime(Base.Lockable(State(Configuration((), mapping, resolution), Dict{Key,NamedTuple}(), 0, :ready, Set{Key}())), resolution)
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
        reconcile!(state, Configuration(Iterators.flatten((remaining, additions)), state.configuration.realms, runtime.resolution), removed)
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
        key ∉ state.unavailable && key ∉ state.configuration.waiting || throw(ArgumentError("Unavailable component: $key"))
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
        waiting = Tuple(sort!(collect(state.configuration.waiting)))
        registered = (order..., waiting...)
        constructed = Tuple(filter(in(keys(state.instances)), order))
        active = Tuple(filter(in(setdiff(keys(state.instances), state.unavailable)), order))
        unavailable = Tuple(sort!(collect(state.unavailable)))
        dependencies = Tuple(key => Tuple(state.configuration.dependencies[key]) for key in registered)
        (; status=lifecyclestatus(state), generation=state.generation, registered, constructed, active, unavailable, dependencies, waiting)
    end
end

function Base.close(runtime::Runtime)
    lock(runtime.state) do state
        lifecyclestatus(state) === :changing && throw(ArgumentError("Reentrant shutdown"))
        reconcile!(state, Configuration((), state.configuration.realms, runtime.resolution))
        state.status = :closed
    end
end

end
