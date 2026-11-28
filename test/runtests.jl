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
        @test runtime[Int] == 7
        @test_throws ArgumentError register!(runtime, independent)
    finally
        close(runtime)
    end

    @test released[]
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
