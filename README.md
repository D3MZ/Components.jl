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

Let $B$ be the partial map from scoped contracts to component identities. For each scope $s$ and contract $T$:

```math
B(s,T)=v \iff s_v=s \land T\in P_v
```

Each binding has at most one provider. Resolution selects the longest prefix of the requested scope that contains the exact contract:

```math
\rho(s,T)=B(p^*,T),
\qquad
p^*=\underset{p\preceq s,\ (p,T)\in\mathrm{dom}(B)}{\arg\max}\ |p|
```

```julia
resolve(providers, scope::Tuple{}, contract) = providers[(scope, contract)]
resolve(providers, scope::Scope, contract) = get(() -> resolve(providers, Base.front(scope), contract), providers, (scope, contract))
```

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
∪(Set{Key}((key,)), (closure!(closures, dependencies, dependency, (path..., key)) for dependency in dependencies[key])...)
```

Closures are memoized. Missing bindings, duplicate identities, duplicate providers and cycles invalidate the configuration before initialization or teardown.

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
order = sort(keys(components); by=key -> (length(closures[key]), key))
```

Initialization follows $\pi$; shutdown follows $\mathrm{reverse}(\pi)$.

```math
u\in D(v)\implies
\mathrm{finish}(g_v)\leq\mathrm{start}(g_u).
```

## Reconfiguration

Given old and new configurations with vertex sets $V_0,V_1$, let $Q$ be the explicitly replaced identities.

```math
\begin{aligned}
\Delta &= Q\cup(V_0\triangle V_1)
\\     &\quad{}\cup\{v\in V_0\cap V_1:D_0(v)\ne D_1(v)\}.
\end{aligned}
```

The affected identities are

```math
A=\Delta\cup\{v\in V_1:C_1(v)\cap\Delta\ne\varnothing\}.
```

```julia
changed = Set{Key}(replaced) ∪ symdiff(before, after) ∪ filter(key -> previous.dependencies[key] ≠ proposed.dependencies[key], before ∩ after)
affected = changed ∪ Set(key for (key, closure) in proposed.closures if !isdisjoint(closure, changed))
```

Let $I$ be the identities of currently constructed instances, and let $\pi|_S$ denote restriction of a sequence to a set $S$.

```math
\begin{aligned}
\mathrm{Stop}  &= \mathrm{reverse}(\pi_0)|_{A\cap I}
\\ \mathrm{Start} &= \pi_1|_A
\end{aligned}
```

```julia
stop = filter(in(affected ∩ keys(state.instances)), reverse(previous.order))
start = filter(in(affected), proposed.order)
```

Stop all affected old instances before starting their replacements. Unaffected instances retain their identity. Each constructed instance receives a monotonically increasing generation.

For $n=|V|$, materialized closures require at most $O(n^2)$ space.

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

## Synchronization

Configuration changes and service lookups are serialized using `Base.Lockable`. Component work can execute independently.

```julia
lock(runtime.state) do state
    # Validate configuration, then reconcile.
end
```

An invalid configuration does not mutate active instances. A failed lifecycle transition marks the runtime failed; shutdown can still be attempted. No automatic rollback, cancellation, resource leasing or module unloading. Component authors own resource acquisition, cleanup and quiescence. Lifecycle callbacks must not reenter the runtime or wait on tasks that access it.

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

## Tests

```sh
julia --project -e 'using Pkg; Pkg.test()'
```

[Implementation](src/Components.jl) · [Contract tests](test/runtests.jl) · [Cordis](https://arxiv.org/abs/2608.25512) · [Julia synchronization](https://docs.julialang.org/en/v1.13/base/parallel/) · [Julia sorting](https://docs.julialang.org/en/v1.13/base/sort/)
