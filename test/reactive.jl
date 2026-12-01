struct LeftValue <: Left end
struct RightValue <: Right end

@testset "Deferred satisfaction" begin
    runtime = Runtime(; deferred=true)
    trace = Symbol[]
    provider = Component(:provider; provides=(Journal,)) do
        push!(trace, :providerstart)
        MemoryJournal(1), () -> push!(trace, :providerstop)
    end
    consumer = Component(:consumer; provides=(Consumer,), requires=(Journal,)) do journal
        push!(trace, :consumerstart)
        Consumer(journal), () -> push!(trace, :consumerstop)
    end
    dependent = Component(:dependent; provides=(Int,), requires=(Consumer,)) do consumer
        push!(trace, :dependentstart)
        consumer.journal.version, () -> push!(trace, :dependentstop)
    end
    independent = Component(:independent; provides=(Float64,)) do
        1.0, Returns(nothing)
    end
    try
        register!(runtime, dependent, consumer, independent)
        @test snapshot(runtime).waiting == (((), :consumer), ((), :dependent))
        @test snapshot(runtime).active == (((), :independent),)
        @test_throws ArgumentError runtime[Int]
        @test isempty(trace)
        register!(runtime, provider)
        @test runtime[Consumer].journal === runtime[Journal]
        @test runtime[Int] == 1
        @test isempty(snapshot(runtime).waiting)
        @test trace == [:providerstart, :consumerstart, :dependentstart]
        unregister!(runtime, :provider)
        @test trace == [:providerstart, :consumerstart, :dependentstart, :dependentstop, :consumerstop, :providerstop]
        @test snapshot(runtime).waiting == (((), :consumer), ((), :dependent))
        @test runtime[Float64] == 1.0
        register!(runtime, provider)
        @test trace[end-2:end] == [:providerstart, :consumerstart, :dependentstart]
        @test isempty(snapshot(runtime).waiting)
    finally
        close(runtime)
    end
end

@testset "Deferred cyclic and scoped dependencies" begin
    runtime = Runtime(; deferred=true, isolated=(((:local,), Journal),))
    left = Component(:left; provides=(Left,), requires=(Right,)) do _
        error("Cycle must remain waiting")
    end
    right = Component(:right; provides=(Right,), requires=(Left,)) do _
        error("Cycle must remain waiting")
    end
    localconsumer = Component(:consumer; scope=(:local, :child), provides=(Consumer,), requires=(Journal,)) do journal
        Consumer(journal), Returns(nothing)
    end
    shared = Component(:root; provides=(Journal,)) do
        MemoryJournal(1), Returns(nothing)
    end
    localprovider = Component(:provider; scope=(:local,), provides=(Journal,)) do
        MemoryJournal(2), Returns(nothing)
    end
    try
        register!(runtime, left, right, localconsumer, shared)
        @test length(snapshot(runtime).waiting) == 3
        @test runtime[Journal].version == 1
        register!(runtime, localprovider)
        @test runtime[Consumer, (:local, :child)].journal === runtime[Journal, (:local,)]
        @test length(snapshot(runtime).waiting) == 2
        replacement = Component(:left; provides=(Left,)) do
            LeftValue(), Returns(nothing)
        end
        replacementright = Component(:right; provides=(Right,), requires=(Left,)) do _
            RightValue(), Returns(nothing)
        end
        reconfigure!(runtime, (replacement, replacementright); remove=(((), :left), ((), :right)))
        @test isempty(snapshot(runtime).waiting)
    finally
        close(runtime)
    end
end

@testset "Reversible stages" begin
    trace = Symbol[]
    stageone() = (push!(trace, :one); (1, () -> push!(trace, :undoone)))
    stagetwo(value) = (push!(trace, :two); (value + 1, () -> push!(trace, :undotwo)))
    failstage(value) = error("Initialization failed")
    @test_throws ErrorException staged(stageone, stagetwo, failstage)()
    @test trace == [:one, :two, :undotwo, :undoone]
    empty!(trace)
    value, shutdown = staged(stageone, stagetwo)()
    @test value == 2
    shutdown()
    shutdown()
    @test trace == [:one, :two, :undotwo, :undoone]

    empty!(trace)
    attempts = Ref(0)
    retryable() = (1, () -> begin
        attempts[] += 1
        attempts[] == 1 && error("Cleanup failed")
        push!(trace, :undoone)
    end)
    runtime = Runtime()
    component = Component(staged(retryable, stagetwo), :staged; provides=(Int,))
    register!(runtime, component)
    @test runtime[Int] == 2
    @test_throws ErrorException unregister!(runtime, :staged)
    @test trace == [:two, :undotwo]
    unregister!(runtime, :staged)
    @test trace == [:two, :undotwo, :undoone]
    close(runtime)

    broken() = (1, () -> error("Recovery failed"))
    @test_throws CompositeException staged(broken, failstage)()
end
