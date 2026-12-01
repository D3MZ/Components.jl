using Test
using Components

abstract type Resource end
abstract type Journal <: Resource end
abstract type Left end
abstract type Right end

mutable struct MemoryJournal <: Journal
    version::Int
end

struct Consumer{J<:Journal}
    journal::J
end

@testset "Composition" begin
    trace = Symbol[]
    runtime = Runtime()

    journal = Component(:journal; provides=(Journal, Resource)) do
        push!(trace, :journalstart)
        MemoryJournal(1), () -> push!(trace, :journalstop)
    end

    consumer = Component(:consumer; provides=(Consumer,), requires=(Journal,)) do journal
        push!(trace, :consumerstart)
        Consumer(journal), () -> push!(trace, :consumerstop)
    end

    independent = Component(:independent; provides=(Vector{Int},)) do
        [1], Returns(nothing)
    end

    try
        register!(runtime, consumer, journal, independent)

        @test trace == [:journalstart, :consumerstart]
        @test runtime[Consumer].journal === runtime[Journal]
        @test runtime[Resource] === runtime[Journal]
        @test runtime[(Journal, Resource, Consumer)] == (runtime[Journal], runtime[Resource], runtime[Consumer])

        retained = runtime[Vector{Int}]
        original = runtime[Journal]

        @test_throws ArgumentError register!(runtime, journal)
        @test_throws KeyError unregister!(runtime, :journal)
        @test runtime[Journal] === original

        duplicate = Component(:duplicate; provides=(Journal,)) do
            error("Duplicate provider must not initialize")
        end
        @test_throws ArgumentError register!(runtime, duplicate)

        replacement = Component(:journal; provides=(Journal, Resource)) do
            push!(trace, :replacementstart)
            MemoryJournal(2), () -> push!(trace, :replacementstop)
        end

        replace!(runtime, replacement)

        @test trace == [:journalstart, :consumerstart, :consumerstop, :journalstop, :replacementstart, :consumerstart]
        @test runtime[Consumer].journal === runtime[Journal]
        @test runtime[Journal] !== original
        @test runtime[Journal].version == 2
        @test runtime[Vector{Int}] === retained

        unregister!(runtime, :consumer)
        @test last(trace) === :consumerstop
        @test_throws KeyError runtime[Consumer]
    finally
        close(runtime)
    end

    @test last(trace) === :replacementstop
end

@testset "Scoped resolution" begin
    runtime = Runtime()

    shared = Component(:journal; provides=(Journal,)) do
        MemoryJournal(1), Returns(nothing)
    end

    override = Component(:journal; scope=(:experimental,), provides=(Journal,)) do
        MemoryJournal(2), Returns(nothing)
    end

    consumer = Component(:consumer; scope=(:experimental, :child), provides=(Consumer,), requires=(Journal,)) do journal
        Consumer(journal), Returns(nothing)
    end

    try
        register!(runtime, consumer, shared)

        @test runtime[Consumer, (:experimental, :child)].journal === runtime[Journal]

        register!(runtime, override)

        @test runtime[Consumer, (:experimental, :child)].journal === runtime[Journal, (:experimental,)]
        @test runtime[(Journal, Consumer), (:experimental, :child)] == (runtime[Journal, (:experimental,)], runtime[Consumer, (:experimental, :child)])
        @test runtime[Journal].version == 1
        @test runtime[Journal, (:experimental,)].version == 2

        unregister!(runtime, :journal; scope=(:experimental,))

        @test runtime[Consumer, (:experimental, :child)].journal === runtime[Journal]
    finally
        close(runtime)
    end
end

@testset "Invalid graph" begin
    runtime = Runtime()

    left = Component(:left; provides=(Left,), requires=(Right,)) do right
        error("Invalid graph must not initialize")
    end

    right = Component(:right; provides=(Right,), requires=(Left,)) do left
        error("Invalid graph must not initialize")
    end

    try
        @test_throws KeyError register!(runtime, left)
        @test_throws ArgumentError register!(runtime, left, right)
    finally
        close(runtime)
    end
end

@testset "Atomic batch lookup" begin
    runtime = Runtime()
    initialized, release, requested = Channel{Nothing}(0), Channel{Nothing}(0), Channel{Nothing}(0)
    started, finished = Channel{Int}(0), Channel{Int}(0)

    journal = Component(:journal; provides=(Journal,)) do
        MemoryJournal(1), Returns(nothing)
    end
    consumer = Component(:consumer; provides=(Consumer,), requires=(Journal,)) do journal
        Consumer(journal), Returns(nothing)
    end
    replacement = Component(:journal; provides=(Journal,)) do
        put!(initialized, nothing)
        take!(release)
        MemoryJournal(2), Returns(nothing)
    end

    try
        register!(runtime, journal, consumer)
        changing = Threads.@spawn replace!(runtime, replacement)
        take!(initialized)
        reading = Threads.@spawn begin
            put!(requested, nothing)
            runtime[(Journal, Consumer)]
        end
        take!(requested)
        put!(release, nothing)
        fetch(changing)
        currentjournal, currentconsumer = fetch(reading)
        @test currentjournal.version == 2
        @test currentconsumer.journal === currentjournal

        changing = Threads.@spawn for version in 3:1002
            replacement = Component(:journal; provides=(Journal,)) do
                MemoryJournal(version), Returns(nothing)
            end
            put!(started, version)
            replace!(runtime, replacement)
            put!(finished, version)
        end
        for version in 3:1002
            @test take!(started) == version
            currentjournal, currentconsumer = runtime[(Journal, Consumer)]
            @test currentconsumer.journal === currentjournal
            @test currentjournal.version ∈ (version - 1, version)
            @test take!(finished) == version
        end
        fetch(changing)
    finally
        close(runtime)
    end
end

@testset "Shutdown completion" begin
    runtime = Runtime()
    draining = Channel{Symbol}(1)
    release = Channel{Symbol}(1)
    stopped = Channel{Symbol}(2)

    journal = Component(:journal; provides=(Journal,)) do
        MemoryJournal(1), () -> put!(stopped, :journal)
    end

    consumer = Component(:consumer; requires=(Journal,)) do journal
        journal, () -> begin
            put!(draining, :consumer)
            take!(release)
            put!(stopped, :consumer)
        end
    end

    register!(runtime, consumer, journal)
    closing = Threads.@spawn close(runtime)

    @test take!(draining) === :consumer
    @test !isready(stopped)
    put!(release, :continue)
    fetch(closing)
    @test take!(stopped) === :consumer
    @test take!(stopped) === :journal
end

@testset "Invalid instance" begin
    runtime = Runtime()
    released = Ref(false)

    invalid = Component(:journal; provides=(Journal,)) do
        1, () -> (released[] = true)
    end

    independent = Component(:independent; provides=(Int,)) do
        7, Returns(nothing)
    end

    try
        register!(runtime, independent)
        @test_throws ArgumentError register!(runtime, invalid)
        @test_throws ArgumentError runtime[Journal]
        @test_throws ArgumentError runtime[(Int, Journal)]
        @test runtime[Int] == 7

        failed = snapshot(runtime)
        @test failed.status === :failed
        @test failed.active == (((), :independent),)
        @test failed.unavailable == (((), :journal),)

        valid = Component(:journal; provides=(Journal,)) do
            MemoryJournal(2), Returns(nothing)
        end

        replace!(runtime, valid)
        @test released[]
        @test runtime[Journal].version == 2
        @test runtime[Int] == 7
        @test snapshot(runtime).status === :ready
        @test snapshot(runtime).unavailable == ()
        @test failed.status === :failed
    finally
        close(runtime)
    end
end

@testset "Batch reconfiguration" begin
    runtime = Runtime()

    journal = Component(:journal; provides=(Journal,)) do
        MemoryJournal(1), Returns(nothing)
    end

    consumer = Component(:consumer; provides=(Consumer,), requires=(Journal,)) do journal
        Consumer(journal), Returns(nothing)
    end

    replacement = Component(:replacement; provides=(Journal,)) do
        MemoryJournal(2), Returns(nothing)
    end

    try
        register!(runtime, consumer, journal)
        original = runtime[Journal]

        @test_throws KeyError unregister!(runtime, :journal)
        @test runtime[Journal] === original

        reconfigure!(runtime, (replacement,); remove=(((), :journal),))

        @test runtime[Journal].version == 2
        @test runtime[Consumer].journal === runtime[Journal]
    finally
        close(runtime)
    end
end

@testset "Explicit isolation" begin
    runtime = Runtime(; isolated=(((:experimental,), Journal),))

    shared = Component(:journal; provides=(Journal, Resource)) do
        MemoryJournal(1), Returns(nothing)
    end

    localjournal = Component(:journal; scope=(:experimental,), provides=(Journal,)) do
        MemoryJournal(2), Returns(nothing)
    end

    consumer = Component(:consumer; scope=(:experimental, :child), provides=(Consumer,), requires=(Journal,)) do journal
        Consumer(journal), Returns(nothing)
    end

    try
        register!(runtime, shared)
        @test_throws KeyError runtime[Journal, (:experimental, :child)]
        @test runtime[Resource, (:experimental, :child)] === runtime[Journal]
        @test_throws KeyError register!(runtime, consumer)

        register!(runtime, localjournal, consumer)
        @test runtime[Consumer, (:experimental, :child)].journal === runtime[Journal, (:experimental,)]
        @test runtime[Journal].version == 1

        @test_throws KeyError unregister!(runtime, :journal; scope=(:experimental,))
        @test runtime[Journal, (:experimental,)].version == 2
    finally
        close(runtime)
    end
end

@testset "Retry initialization" begin
    runtime = Runtime()
    attempts = Ref(0)
    journal = Component(:journal; provides=(Journal,)) do
        attempts[] += 1
        attempts[] == 1 && error("Transient initialization failure")
        MemoryJournal(1), Returns(nothing)
    end

    consumer = Component(:consumer; provides=(Consumer,), requires=(Journal,)) do journal
        Consumer(journal), Returns(nothing)
    end

    try
        @test_throws ErrorException register!(runtime, consumer, journal)
        @test snapshot(runtime).constructed == ()
        @test_throws ArgumentError runtime[Consumer]

        reconfigure!(runtime)
        @test runtime[Consumer].journal === runtime[Journal]
        @test snapshot(runtime).status === :ready
    finally
        close(runtime)
    end
end

@testset "Retry shutdown" begin
    runtime = Runtime()
    attempts = Ref(0)
    trace = Symbol[]

    journal = Component(:journal; provides=(Journal,)) do
        MemoryJournal(1), () -> push!(trace, :journal)
    end

    consumer = Component(:consumer; provides=(Consumer,), requires=(Journal,)) do journal
        Consumer(journal), () -> begin
            attempts[] += 1
            attempts[] == 1 && error("Transient shutdown failure")
            push!(trace, :consumer)
        end
    end

    replacement = Component(:journal; provides=(Journal,)) do
        MemoryJournal(2), Returns(nothing)
    end

    try
        register!(runtime, journal, consumer)
        @test_throws ErrorException replace!(runtime, replacement)
        @test trace == Symbol[]
        @test snapshot(runtime).constructed == (((), :journal), ((), :consumer))

        replace!(runtime, replacement)
        @test trace == [:consumer, :journal]
        @test runtime[Consumer].journal === runtime[Journal]
        @test runtime[Journal].version == 2
    finally
        close(runtime)
    end
end

@testset "Shared realms" begin
    runtime = Runtime(; realms=(((:left,), Journal) => :shared, ((:right,), Journal) => :shared))

    root = Component(:journal; provides=(Journal, Resource)) do
        MemoryJournal(1), Returns(nothing)
    end

    shared = Component(:journal; scope=(:left,), provides=(Journal,)) do
        MemoryJournal(2), Returns(nothing)
    end

    consumer = Component(:consumer; scope=(:right, :child), provides=(Consumer,), requires=(Journal,)) do journal
        Consumer(journal), Returns(nothing)
    end

    duplicate = Component(:journal; scope=(:right,), provides=(Journal,)) do
        error("Duplicate realm provider must not initialize")
    end

    replacement = Component(:journal; scope=(:left,), provides=(Journal,)) do
        MemoryJournal(3), Returns(nothing)
    end

    try
        register!(runtime, root)
        @test_throws KeyError runtime[Journal, (:right, :child)]
        @test runtime[Resource, (:right, :child)] === runtime[Journal]

        register!(runtime, shared, consumer)
        @test runtime[Consumer, (:right, :child)].journal === runtime[Journal, (:left,)]
        @test_throws ArgumentError register!(runtime, duplicate)

        original = runtime[Journal]
        replace!(runtime, replacement)
        @test runtime[Consumer, (:right, :child)].journal === runtime[Journal, (:left,)]
        @test runtime[Journal, (:right,)].version == 3
        @test runtime[Journal] === original
        @test_throws KeyError unregister!(runtime, :journal; scope=(:left,))
    finally
        close(runtime)
    end
end

@testset "Dependency algebra" begin
    dependencies = Dict(:journal => (), :logging => (), :sessions => (:journal,), :audit => (:journal,), :agent => (:sessions, :audit))
    closures = Components.dependencyclosures(dependencies)

    @test closures[:agent] == Set((:journal, :sessions, :audit, :agent))
    @test Components.dependencyclosure(closures, (:agent, :logging)) == Set(keys(dependencies))
    @test Components.dependentclosure(closures, Set((:journal,))) == Set((:journal, :sessions, :audit, :agent))
    @test Components.dependencylayer(closures, 2) == Set((:sessions, :audit))
    @test Components.isdependencyindependent(closures, :sessions, :audit)
    @test !Components.isdependencyindependent(closures, :journal, :agent)
    @test Components.topologicalorder(closures) == [:journal, :logging, :audit, :sessions, :agent]

    proposed = merge(dependencies, Dict(:sessions => (:logging,), :tracing => ()))
    delete!(proposed, :audit)
    @test Components.dependencychanges(dependencies, proposed) == Set((:sessions, :audit, :tracing))
end

@testset "Lifecycle scope" begin
    runtime = Runtime()

    journal = Component(:journal; provides=(Journal,)) do
        @test snapshot(runtime).status === :changing
        @test_throws ArgumentError reconfigure!(runtime)
        @test_throws ArgumentError runtime[Journal]
        @test_throws ArgumentError close(runtime)

        MemoryJournal(1), Returns(nothing)
    end

    try
        register!(runtime, journal)
        @test snapshot(runtime).status === :ready
        @test runtime[Journal].version == 1
    finally
        close(runtime)
    end
end

include("reactive.jl")
