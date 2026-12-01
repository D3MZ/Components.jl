# Components.jl

[![CI](https://github.com/D3MZ/Components.jl/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/D3MZ/Components.jl/actions/workflows/ci.yml)

Dependency composition and lifecycle management of Julia instances. Julia 1.13+, no runtime dependencies.

## Component

```math
v=(s,n,P,R,f)
```

| Symbol | Julia |
|---|---|
| $s$ | Scope: tuple of symbols |
| $n$ | Component name |
| $P$ | Provided contract types |
| $R$ | Required contract types, in argument order |
| $f$ | Initialization function |

The component identity is $(s,n)$. The service identity is $(s,T)$ for a Julia type $T$.

```math
f(x_1,\ldots,x_k)=(x,g)
\qquad
\forall T\in P:\ x\in T
```

Here $g$ is a zero-argument shutdown function. $P=\varnothing$ represents a contribution-only component.

## Resolution

Let $M$ be a partial map from scoped contracts to named realms or canonical scopes. The effective binding is

```math
r(s,T)=
\begin{cases}
M(s,T)&(s,T)\in\mathrm{dom}(M)\\
s&\text{otherwise}
\end{cases}
\qquad
k(s,T)=(r(s,T),T).
```

```julia
realmkey(realms, scope, contract) = (get(realms, (scope, contract), scope), contract)
```

Each provided contract maps to its component identity:

```math
\forall T\in P_v:\ B(k(s_v,T))=v.
```

Each binding has at most one provider. The deepest explicitly mapped ancestor determines the fallback boundary:

```math
b(s,T)=\underset{p\preceq s,\ (p,T)\in\mathrm{dom}(M)\ \lor\ p=()}{\arg\max}\ |p|.
```

Resolution chooses the closest available binding at or below that boundary.

```math
\rho(s,T)=B(k(p^*,T)),
\qquad
p^*=\underset{b(s,T)\preceq p\preceq s,\ k(p,T)\in\mathrm{dom}(B)}{\arg\max}\ |p|.
```

```julia
resolve(providers, scope::Tuple{}, contract, realms) = providers[realmkey(realms, scope, contract)]

function resolve(providers, scope::Scope, contract, realms)
    get(providers, realmkey(realms, scope, contract)) do
        (scope, contract) ∉ keys(realms) || throw(KeyError((scope, contract)))
        resolve(providers, Base.front(scope), contract, realms)
    end
end
```

Isolation is the special case $M(s,T)=s$. Shared realms are the case $M(s_1,T)=M(s_2,T)$. Both use the same map.

```julia
runtime = Runtime(; isolated=(((:experimental,), IO),))

runtime = Runtime(; realms=(((:left,), IO) => :shared, ((:right,), IO) => :shared))
```

Named realms are separate from ordinary tuple scopes. Descendants inherit the closest mapped binding unless they have a nearer provider or mapping. An absent binding at a mapped boundary does not fall back to the root. Realm mappings are fixed at runtime construction; explicit mappings take precedence over isolation shorthand.

## Dependency closure

Let $V$ be the component identities, and $D(v)$ the ordered sequence of resolved providers:

```math
D(v)=\bigl(\rho(s_v,T)\bigr)_{T\in R_v}
```

The dependency graph is acyclic. Its reflexive transitive closure is

```math
C(v)=\{v\}\cup\bigcup_{u\in D(v)}C(u).
```

```julia
∪(Set{K}((component,)), (dependencyclosure!(closures, dependencies, dependency, (path..., component)) for dependency in dependencies[component])...)
```

`dependencyclosures(dependencies)` computes and memoizes $C(v)$ for every vertex. The strict runtime rejects missing bindings and cycles before initialization or teardown. Deferred mode instead retains unsupported components. Duplicate identities and providers are rejected in both modes. Closure queries are available explicitly but the runtime does not materialize them.

For a selection $S\subseteq V$, the required dependency closure is

```math
C(S)=\bigcup_{v\in S}C(v).
```

```julia
dependencyclosure(closures::AbstractDict{K}, selected) where K = ∪(Set{K}(), (closures[component] for component in selected)...)
```

The reverse dependency closure identifies all vertices depending on at least one selected vertex:

```math
C^{-1}(S)=\{v\in V:C(v)\cap S\ne\varnothing\}.
```

Here $C^{-1}$ denotes reverse reachability, not an inverse function.

```julia
dependentclosure(closures::AbstractDict{K}, selected::AbstractSet) where K = Set{K}(component for (component, closure) in closures if !isdisjoint(closure, selected))
```

Both closures include the selected vertices that belong to the graph. Selecting components for a profile is a dependency-closure query on a validated catalog, not a separate orchestration mechanism.

## Ordering

```math
u\in D(v)\implies C(u)\subsetneq C(v)
\implies |C(u)|<|C(v)|
```

A topological ordering therefore follows directly from sorting by closure cardinality:

```math
\pi=\mathrm{sort}_{v\mapsto (|C(v)|,v)}(V).
```

```julia
topologicalorder(closures) = sort(keys(closures); by=component -> (length(closures[component]), component))
```

The runtime computes its own topological order by dependency depth and identity using a reverse-adjacency readiness worklist. Initialization follows that order; shutdown follows its reverse. Closure-cardinality order above remains available as an explicit query. Independent components can therefore have a different relative lifecycle order.

```math
u\in D(v)\implies
\mathrm{finish}(g_v)\leq\mathrm{start}(g_u).
```

## Dependency layers

A dependency layer is the set of vertices with closure cardinality $k$:

```math
L(k)=\{v\in V:|C(v)|=k\}.
```

```julia
dependencylayer(closures::AbstractDict{K}, cardinality) where K = Set{K}(component for (component, closure) in closures if length(closure) == cardinality)
```

The dependency-independence predicate is

```math
\mathrm{independent}(u,v)\iff u\notin C(v)\land v\notin C(u).
```

```julia
isdependencyindependent(closures, firstcomponent, secondcomponent) = firstcomponent ∉ closures[secondcomponent] && secondcomponent ∉ closures[firstcomponent]
```

Distinct vertices within a layer are dependency-independent. This does not establish independence of their effects. Lifecycle execution remains sequential.

## Reconfiguration

Given old and new configurations with vertex sets $V_0,V_1$, let $Q$ be the explicitly replaced identities and $U$ the unavailable identities from previous failures.

```math
\begin{aligned}
\delta(D_0,D_1)&=(V_0\triangle V_1)\cup\{v\in V_0\cap V_1:D_0(v)\ne D_1(v)\}\\
\Delta &= U\cup Q\cup\delta(D_0,D_1).
\end{aligned}
```

The affected identities are

```math
A=\Delta\cup C_1^{-1}(\Delta).
```

```julia
function dependencychanges(previous, proposed)
    before, after = keys(previous), keys(proposed)
    symdiff(before, after) ∪ filter(component -> previous[component] ≠ proposed[component], before ∩ after)
end

changedcomponents(previous, proposed, replaced, unavailable) = unavailable ∪ replaced ∪ dependencychanges(previous, proposed)

affectedcomponents(closures, changed) = changed ∪ dependentclosure(closures, changed)
```

Let $I$ be the identities of currently constructed instances, and let $\pi|_S$ denote restriction of a sequence to a set $S$.

```math
\begin{aligned}
\mathrm{Stop}  &= \mathrm{reverse}(\pi_0)|_{A\cap I}
\\ \mathrm{Start} &= \pi_1|_A
\end{aligned}
```

```julia
activationorder(order, affected) = filter(in(affected), order)

shutdownorder(order, affected, constructed) = reverse(activationorder(order, affected ∩ constructed))
```

The lifecycle plan is a pure function of the two configurations and the instance sets:

```julia
function lifecycleplan(previous::Configuration, proposed::Configuration, constructed, unavailable, replaced=())
    changed = changedcomponents(previous.dependencies, proposed.dependencies, replaced, unavailable)
    changed = changed ∪ symdiff(previous.waiting, proposed.waiting)
    affected = affectedby(proposed.dependents, changed)
    (; affected, stop=shutdownorder(previous.order, affected, constructed), start=activationorder(proposed.order, affected))
end
```

Stop all affected old instances before starting their replacements. Unaffected instances retain their identity. Each constructed instance receives a monotonically increasing generation.

Explicit closure queries can require $O(n^2)$ space. Runtime configuration retains only direct and reverse edges, readiness order and waiting identities, using $O(|V|+|E|)$ graph storage (excluding contract and instance data). Each configuration still rebuilds direct edges.

## Reversible effects

For genuinely reversible state transformations $f_i$ with left inverses $g_i$:

```math
g_i\circ f_i=\mathrm{id}
```

```math
F=f_n\circ\cdots\circ f_1,
\qquad
G=g_1\circ\cdots\circ g_n,
\qquad
G\circ F=\mathrm{id}.
```

```julia
forward = ∘(reverse(effects)..., identity)
backward = ∘(inverses..., identity)
```

Lifecycle shutdown uses the same reverse-order principle. Disposal is not a guarantee of reversing external side effects.

## Confluence

Let $\simeq$ denote observational equivalence preserved by composition on the relevant states. For independent component effects:

```math
f_i\circ f_j\simeq f_j\circ f_i
```

With reversible effects:

```math
g_i\circ f_i\simeq\mathrm{id}
\quad\Longrightarrow\quad
g_i\circ f_j\circ f_i\simeq f_j
```

For valid topological orders of the same configuration, assuming termination and commuting independent effects:

```math
F_{\pi_1}(S)\simeq F_{\pi_2}(S)
```

Independence includes shared resources and external effects, not merely the absence of a dependency edge. These are component-author assumptions, not properties inferred or enforced by the engine. Instance generations and incidental diagnostics need not be observationally identical.

## Deferred satisfaction

```julia
runtime = Runtime(; deferred=true)
register!(runtime, writer)
snapshot(runtime).waiting
register!(runtime, buffer)
unregister!(runtime, :buffer)
```

Unsupported components remain registered but inactive. A new provider activates its supported dependents; removing a provider drains dependent instances before removing it. Cycles and missing dependencies remain waiting. Strict registration is still the default. Scope fallback and explicit isolation boundaries are unchanged.

## Staged initialization

```julia
component = Component(staged(acquire, configure, initialize), :resource; provides=(Resource,))
```

The first stage receives injected dependencies; later stages receive the previous value. Each returns its next value and a zero-argument recovery callback. Completed stages recover in reverse order if a later stage throws, and form an idempotent shutdown on success. A failed shutdown callback is retained for retry; earlier successful shutdown callbacks are not repeated. If initialization and recovery both fail, both exceptions propagate. Stages must recover any work that throws before yielding an inverse.

## Failure boundary

Before executing a validated plan with affected identities $A$, mark those identities unavailable:

```math
U_1=U_0\cup A.
```

After successful execution:

```math
U_2=U_1\setminus A.
```

An exception interrupts execution before the subtraction. No exception classification or separate recovery algorithm is needed. Accessible instances are

```math
I_{\mathrm{accessible}}=I\setminus U.
```

```julia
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
```

The task-local scope marks the transition in progress and is restored by Julia when execution exits. The runtime defaults to failed until completion. Exceptions propagate directly. The mathematical plan is independent of synchronization and lifecycle effects.

Explicit reconfiguration includes $U$ in $\Delta$ and uses the same dependency ordering.

```julia
reconfigure!(runtime)        # Retry the retained configuration
replace!(runtime, component) # Repair and reconcile
```

If shutdown failed, the retained configuration is the previous graph; if initialization failed, it is the proposed graph. Constructed instances are stopped in reverse dependency order before reconstruction. Component authors own retry-safe cleanup. No automatic retries or rollback.

## Introspection

```julia
snapshot(runtime)
```

The returned immutable named tuple contains status, generation, registered identities, constructed identities, accessible active identities, unavailable identities, resolved dependencies and waiting identities. It contains no mutable registry or service references.

## Synchronization

Configuration changes and service lookups are serialized using `Base.Lockable`. Component work can execute independently.

Resolve several contracts from one configuration with a tuple lookup:

```julia
writer, buffer = runtime[(Writer, IO)]
writer, buffer = runtime[(Writer, IO), (:experimental,)]
```

The tuple is captured under one lock, so concurrent reconfiguration cannot mix old and new instances within that lookup. Separate lookups may observe different configurations. The returned references are not resource leases; their owners still govern shutdown and quiescence.

```julia
lock(runtime.state) do state
    # Validate configuration, then reconcile.
end
```

An invalid configuration does not mutate active instances. No automatic rollback, cancellation, resource leasing or module unloading. Component authors own resource acquisition, cleanup and quiescence. Lifecycle callbacks must not reenter the runtime or wait on tasks that access it.

## Dynamic code

Lifecycle entry points use Julia's `invokelatest` to permit methods defined after the caller's world age.

```julia
value, shutdown = invokelatest(component.start, dependencies...)
invokelatest(state.instances[key].shutdown)
```

Ordinary service calls use normal dispatch. The engine manages instances, not module loading or source-code reloading.

## Usage

```julia
using Components

struct Writer{I<:IO}
    io::I
end

buffer = Component(:buffer; provides=(IO,)) do
    io = IOBuffer()
    io, () -> close(io)
end

writer = Component(:writer; provides=(Writer,), requires=(IO,)) do io
    Writer(io), () -> flush(io)
end

runtime = Runtime()

register!(runtime, writer, buffer)
runtime[Writer].io === runtime[IO]

replace!(runtime, buffer)
unregister!(runtime, :writer)

close(runtime)
```

`replace!` reconstructs the affected dependents. Different contract types and scopes may coexist; duplicate registration requires explicit replacement.

Batch registration, removal and replacement validate one proposed graph:

```julia
reconfigure!(runtime, (newbuffer, newwriter); remove=(((), :buffer), ((), :writer)))
```

An identity present in both the removal and addition sets is replaced. The runtime does not pass through intermediate invalid configurations.

## Tests

Test the engine's resolution, lifecycle ordering, replacement, isolation, recovery and failure handling; do not test elementary algebraic identities or arbitrary component behavior.

```sh
julia --project -e 'using Pkg; Pkg.test()'
```

[Reactive benchmarks](benchmark/reactive/run.jl) · [Implementation](src/Components.jl) · [Contract tests](test/runtests.jl) · [Cordis](https://arxiv.org/abs/2608.25512) · [Julia synchronization](https://docs.julialang.org/en/v1.13/base/parallel/) · [Julia sorting](https://docs.julialang.org/en/v1.13/base/sort/)
