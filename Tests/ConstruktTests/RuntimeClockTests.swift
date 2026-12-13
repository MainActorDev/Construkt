import Foundation
import Testing
@testable import ConstruktKit
import ConstruktTesting

/// Deterministic policy tests driven by `ManualRuntimeClock` and explicit effect gates.
@Suite("RuntimeClock", .serialized)
struct RuntimeClockTests {

    // MARK: - Debounce with manual clock

    @Test("Manual clock: debounce burst fires one effect only after advance")
    func manualClockDebounceBurst() async {
        let manual = ManualRuntimeClock()
        let env = makeRuntime(clock: manual.clock)

        await env.runtime.send(.search("a"))
        await env.runtime.send(.search("ab"))
        await env.runtime.send(.search("abc"))
        await manual.waitForSleepers(count: 1)

        #expect(manual.pendingSleeperCount == 1)
        #expect(await env.gates.starts().isEmpty)

        manual.advance(by: 0.25)
        await yieldMany()
        #expect(manual.pendingSleeperCount == 1)
        #expect(await env.gates.starts().isEmpty)
        #expect(await env.runtime.currentState().searches.isEmpty)

        manual.advance(by: 0.25)
        await env.runtime.waitUntilIdle()

        #expect(manual.pendingSleeperCount == 0)
        #expect(await env.gates.starts() == ["search:abc"])
        #expect(await env.runtime.currentState().searches == ["abc"])
    }

    @Test("Manual clock: separate bursts fire separately")
    func manualClockSeparateBursts() async {
        let manual = ManualRuntimeClock()
        let env = makeRuntime(clock: manual.clock)

        await env.runtime.send(.search("a"))
        await manual.waitForSleepers(count: 1)
        manual.advance(by: 0.5)
        await env.runtime.waitUntilIdle()

        await env.runtime.send(.search("b"))
        await env.runtime.send(.search("bc"))
        await manual.waitForSleepers(count: 1)
        manual.advance(by: 0.5)
        await env.runtime.waitUntilIdle()

        #expect(await env.runtime.currentState().searches == ["a", "bc"])
    }

    @Test("Manual clock: shutdown cancels a pending debounce sleep")
    func manualClockShutdownCancelsSleep() async {
        let manual = ManualRuntimeClock()
        let env = makeRuntime(clock: manual.clock)

        await env.runtime.send(.search("a"))
        await manual.waitForSleepers(count: 1)
        await env.runtime.shutdown()

        #expect(manual.pendingSleeperCount == 0)
        manual.advance(by: 1)
        await yieldMany()
        #expect(await env.gates.starts().isEmpty)
    }

    @Test("ManualRuntimeClock resumes only due sleepers")
    func manualClockResumesOnlyDueSleepers() async throws {
        let manual = ManualRuntimeClock()
        let clock = manual.clock

        let short = Task { try await clock.sleep(1) }
        let long = Task { try await clock.sleep(2) }
        await manual.waitForSleepers(count: 2)

        manual.advance(by: 1)
        try await short.value
        #expect(manual.pendingSleeperCount == 1)
        #expect(manual.now == 1)

        manual.advance(by: 1)
        try await long.value
        #expect(manual.pendingSleeperCount == 0)
    }

    @Test("ManualRuntimeClock cancellation throws and frees the sleeper")
    func manualClockCancellation() async {
        let manual = ManualRuntimeClock()
        let clock = manual.clock

        let task = Task { () -> Bool in
            do {
                try await clock.sleep(10)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        await manual.waitForSleepers(count: 1)
        task.cancel()

        #expect(await task.value)
        #expect(manual.pendingSleeperCount == 0)
    }

    // MARK: - Live clock default

    @Test("Default configuration keeps live clock debounce behaviour")
    func liveClockIsDefault() async {
        let env = makeRuntime(configuration: RuntimeConfiguration())
        let start = Date()

        await env.runtime.send(.search("live"))
        await env.runtime.waitUntilIdle()

        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed >= 0.45)
        #expect(await env.runtime.currentState().searches == ["live"])
    }

    @Test("RuntimeClock.live sleeps on wall clock and honours cancellation")
    func liveClockSleepsAndCancels() async {
        let start = Date()
        try? await RuntimeClock.live.sleep(0.05)
        #expect(Date().timeIntervalSince(start) >= 0.045)

        let task = Task { () -> Bool in
            do {
                try await RuntimeClock.live.sleep(10)
                return false
            } catch {
                return true
            }
        }
        task.cancel()
        #expect(await task.value)
    }

    @Test("Legacy RuntimeConfiguration initialiser still compiles and keeps values")
    func legacyConfigurationInit() {
        let configuration = RuntimeConfiguration(journalCapacity: 0, emitsInitialStateOnSubscription: false)
        #expect(configuration.journalCapacity == 1)
        #expect(configuration.emitsInitialStateOnSubscription == false)

        let withClock = RuntimeConfiguration(clock: .immediate)
        #expect(withClock.journalCapacity == 300)
        #expect(withClock.emitsInitialStateOnSubscription)
    }

    // MARK: - Policies

    @Test("Restartable cancels running effect and its feedback never reaches state")
    func restartableCancelledFeedbackIsDropped() async {
        let env = makeRuntime()

        await env.runtime.send(.restart("first"))
        await env.gates.waitUntilStarted("restart:first")
        await env.gates.open("restart:second")
        await env.runtime.send(.restart("second"))
        await env.runtime.waitUntilIdle()

        #expect(await env.runtime.currentState().restarts == ["second"])

        await env.gates.open("restart:first")
        let observedCancel = await eventually {
            await env.runtime.journalSnapshot().contains { entry in
                if case .effectCancelled(.restart("first")) = entry.event {
                    return true
                }
                return false
            }
        }

        #expect(observedCancel)
        #expect(await env.gates.starts() == ["restart:first", "restart:second"])
        #expect(await env.runtime.currentState().restarts == ["second"])
        let completedFirst = await env.runtime.journalSnapshot().contains { entry in
            if case .effectCompleted(.restart("first"), _) = entry.event {
                return true
            }
            return false
        }
        #expect(completedFirst == false)
    }

    @Test("dropIfRunning ignores a second submit while the first runs")
    func dropIfRunningIgnoresSecondSubmit() async {
        let env = makeRuntime()

        await env.runtime.send(.drop("first"))
        await env.gates.waitUntilStarted("drop:first")
        await env.runtime.send(.drop("second"))

        let dropped = await env.runtime.journalSnapshot().contains { entry in
            if case .effectDropped(.drop("second"), .alreadyRunning) = entry.event {
                return true
            }
            return false
        }
        #expect(dropped)

        await env.gates.open("drop:first")
        await env.runtime.waitUntilIdle()

        #expect(await env.gates.starts() == ["drop:first"])
        #expect(await env.runtime.currentState().drops == ["first"])
    }

    @Test("staleStrategy .accept keeps effect results across newer intents")
    func staleAcceptKeepsResult() async {
        let env = makeRuntime()

        await env.runtime.send(.loadAccepting(7))
        await env.gates.waitUntilStarted("accept")
        await env.runtime.send(.increment)
        await env.runtime.send(.increment)
        await env.gates.open("accept")
        await env.runtime.waitUntilIdle()

        let state = await env.runtime.currentState()
        #expect(state.counter == 2)
        #expect(state.accepted == 7)
    }

    @Test("staleStrategy .drop discards effect results after newer intents")
    func staleDropDiscardsResult() async {
        let env = makeRuntime()

        await env.runtime.send(.loadDropping(9))
        await env.gates.waitUntilStarted("stale")
        await env.runtime.send(.increment)
        await env.gates.open("stale")
        await env.runtime.waitUntilIdle()

        let state = await env.runtime.currentState()
        let droppedStale = await env.runtime.journalSnapshot().contains { entry in
            if case .effectDropped(.loadDropping(9), .staleEpoch) = entry.event {
                return true
            }
            return false
        }
        #expect(state.counter == 1)
        #expect(state.dropped == nil)
        #expect(droppedStale)
    }

    // MARK: - Helpers

    private struct Environment {
        let runtime: FeatureRuntime<ClockTestFeature>
        let gates: EffectGates
    }

    private func makeRuntime(clock: RuntimeClock) -> Environment {
        makeRuntime(configuration: RuntimeConfiguration(clock: clock))
    }

    private func makeRuntime(
        configuration: RuntimeConfiguration = RuntimeConfiguration(clock: .immediate)
    ) -> Environment {
        let gates = EffectGates()
        let runtime = FeatureRuntime<ClockTestFeature>(
            dependencies: .init(gates: gates),
            configuration: configuration
        ) { effect, dependencies in
            switch effect {
            case .search(let query):
                await dependencies.gates.pass("search:\(query)")
                return .init(intents: [.applySearch(query)])
            case .restart(let label):
                await dependencies.gates.pass("restart:\(label)")
                return .init(intents: [.applyRestart(label)])
            case .drop(let label):
                await dependencies.gates.pass("drop:\(label)")
                return .init(intents: [.applyDrop(label)])
            case .loadAccepting(let value):
                await dependencies.gates.pass("accept")
                return .init(intents: [.applyAccepted(value)])
            case .loadDropping(let value):
                await dependencies.gates.pass("stale")
                return .init(intents: [.applyDropped(value)])
            }
        }
        return Environment(runtime: runtime, gates: gates)
    }
}

private func yieldMany(_ count: Int = 50) async {
    for _ in 0..<count {
        await Task.yield()
    }
}

/// Polls an async condition (yield + 1 ms back-off), bounded to ~2 s.
private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() {
            return true
        }
        await Task.yield()
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return await condition()
}

/// Records effect starts and holds gated effects until the test opens their gate.
/// Gate waits deliberately ignore task cancellation so cancelled effects still return
/// feedback, which lets tests prove the runtime discards it.
private actor EffectGates {
    private var started: [String] = []
    private var opened: Set<String> = ["search:a", "search:ab", "search:abc", "search:b", "search:bc", "search:live"]
    private var blocked: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var startWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func pass(_ label: String) async {
        started.append(label)
        startWaiters.removeValue(forKey: label)?.forEach { $0.resume() }

        guard !opened.contains(label) else {
            return
        }

        await withCheckedContinuation { continuation in
            blocked[label, default: []].append(continuation)
        }
    }

    func open(_ label: String) {
        opened.insert(label)
        blocked.removeValue(forKey: label)?.forEach { $0.resume() }
    }

    func waitUntilStarted(_ label: String) async {
        guard !started.contains(label) else {
            return
        }

        await withCheckedContinuation { continuation in
            startWaiters[label, default: []].append(continuation)
        }
    }

    func starts() -> [String] {
        started
    }
}

private struct ClockTestFeature: FeatureSpec {
    struct State: Equatable, Sendable {
        var counter = 0
        var searches: [String] = []
        var restarts: [String] = []
        var drops: [String] = []
        var accepted: Int?
        var dropped: Int?
    }

    enum Intent: Sendable {
        case increment
        case search(String)
        case applySearch(String)
        case restart(String)
        case applyRestart(String)
        case drop(String)
        case applyDrop(String)
        case loadAccepting(Int)
        case applyAccepted(Int)
        case loadDropping(Int)
        case applyDropped(Int)
    }

    enum Effect: Hashable, Sendable {
        case search(String)
        case restart(String)
        case drop(String)
        case loadAccepting(Int)
        case loadDropping(Int)
    }

    enum Output: Sendable {
        case none
    }

    struct Dependencies: Sendable {
        let gates: EffectGates
    }

    static var initialState: State {
        .init()
    }

    static func reduce(state: inout State, intent: Intent) -> ReduceResult<Effect, Output> {
        switch intent {
        case .increment:
            state.counter += 1
            return .none
        case .search(let query):
            return .init(effects: [.search(query)])
        case .applySearch(let query):
            state.searches.append(query)
            return .none
        case .restart(let label):
            return .init(effects: [.restart(label)])
        case .applyRestart(let label):
            state.restarts.append(label)
            return .none
        case .drop(let label):
            return .init(effects: [.drop(label)])
        case .applyDrop(let label):
            state.drops.append(label)
            return .none
        case .loadAccepting(let value):
            return .init(effects: [.loadAccepting(value)])
        case .applyAccepted(let value):
            state.accepted = value
            return .none
        case .loadDropping(let value):
            return .init(effects: [.loadDropping(value)])
        case .applyDropped(let value):
            state.dropped = value
            return .none
        }
    }

    static func policy(for effect: Effect) -> EffectPolicy {
        switch effect {
        case .search:
            return .debounce("search", 0.5)
        case .restart:
            return .restartable("restart")
        case .drop:
            return .dropIfRunning("drop")
        case .loadAccepting, .loadDropping:
            return .concurrent
        }
    }

    static func staleStrategy(for effect: Effect) -> StaleEffectStrategy {
        switch effect {
        case .loadDropping:
            return .drop
        case .search, .restart, .drop, .loadAccepting:
            return .accept
        }
    }
}
