import Combine
import Foundation
import Testing
import ConstruktKit
import ConstruktSwiftUI
import ConstruktTesting

/// Policies of a follow-up effect scheduled from another effect's feedback.
enum FollowUpPolicy: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case concurrent
    case latest
    case queue
    case dropIfRunning
    case restartable

    var testDescription: String { rawValue }

    fileprivate func effect(_ value: String) -> PolicyFeature.Effect {
        switch self {
        case .concurrent: return .concurrent(value)
        case .latest: return .latest(value)
        case .queue: return .queued(value)
        case .dropIfRunning: return .dropIfRunning(value)
        case .restartable: return .restartable(value)
        }
    }
}

// MARK: - Shared policy suite (FeatureRuntime and FeatureObservableStore)

/// The two owners of the shared feature engine.
enum PolicyRuntimeKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case actorRuntime
    case observableStore

    var testDescription: String { rawValue }
}

/// Every `EffectPolicy`, stale strategy, error mapping, idle wait and shutdown path, run against
/// both `FeatureRuntime` and `FeatureObservableStore`. Effects are held by explicit gates and
/// debounce uses `ManualRuntimeClock`, so no test depends on wall-clock timing.
@Suite("Runtime policies (FeatureRuntime + FeatureObservableStore)", .serialized)
@MainActor
struct RuntimePolicyConformanceTests {

    @Test("concurrent: effects run together, feedback applies in completion order", arguments: PolicyRuntimeKind.allCases)
    func concurrentFeedbackInCompletionOrder(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.concurrent("A")))
        await env.harness.send(.start(.concurrent("B")))
        await env.gates.waitUntilStarted("concurrent:A")
        await env.gates.waitUntilStarted("concurrent:B")

        await env.gates.open("concurrent:B")
        let appliedB = await eventually { await env.harness.state().log == ["concurrent:B"] }
        #expect(appliedB)

        await env.gates.open("concurrent:A")
        await env.harness.waitUntilIdle()

        #expect(await env.harness.state().log == ["concurrent:B", "concurrent:A"])
    }

    @Test("latest: only the newest generation's feedback is applied", arguments: PolicyRuntimeKind.allCases)
    func latestKeepsNewestGeneration(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.latest("1")))
        await env.harness.send(.start(.latest("2")))
        await env.gates.waitUntilStarted("latest:1")
        await env.gates.waitUntilStarted("latest:2")

        await env.gates.open("latest:1")
        let superseded = await eventually {
            await env.harness.journal().contains { entry in
                if case .effectDropped(.latest("1"), .supersededByLatest) = entry.event {
                    return true
                }
                return false
            }
        }
        #expect(superseded)

        await env.gates.open("latest:2")
        await env.harness.waitUntilIdle()

        #expect(await env.harness.state().log == ["latest:2"])
    }

    @Test("queue: same-key effects run one after another", arguments: PolicyRuntimeKind.allCases)
    func queueSerializesByKey(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.queued("A")))
        await env.harness.send(.start(.queued("B")))
        await env.gates.waitUntilStarted("queued:A")
        await yieldMany()
        #expect(await env.gates.starts() == ["queued:A"])

        await env.gates.open("queued:A")
        await env.gates.waitUntilStarted("queued:B")
        #expect(await env.harness.state().log == ["queued:A"])

        await env.gates.open("queued:B")
        await env.harness.waitUntilIdle()

        #expect(await env.gates.starts() == ["queued:A", "queued:B"])
        #expect(await env.harness.state().log == ["queued:A", "queued:B"])
    }

    @Test("dropIfRunning: a second submit while running is dropped", arguments: PolicyRuntimeKind.allCases)
    func dropIfRunningDropsSecond(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.dropIfRunning("first")))
        await env.gates.waitUntilStarted("dropIfRunning:first")
        await env.harness.send(.start(.dropIfRunning("second")))

        let dropped = await env.harness.journal().contains { entry in
            if case .effectDropped(.dropIfRunning("second"), .alreadyRunning) = entry.event {
                return true
            }
            return false
        }
        #expect(dropped)

        await env.gates.open("dropIfRunning:first")
        await env.harness.waitUntilIdle()

        #expect(await env.gates.starts() == ["dropIfRunning:first"])
        #expect(await env.harness.state().log == ["dropIfRunning:first"])
    }

    @Test("restartable: the previous effect is cancelled and its late reply never applies", arguments: PolicyRuntimeKind.allCases)
    func restartableCancelsPrevious(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.restartable("first")))
        await env.gates.waitUntilStarted("restartable:first")
        await env.gates.open("restartable:second")
        await env.harness.send(.start(.restartable("second")))
        let appliedSecond = await eventually { await env.harness.state().log == ["restartable:second"] }
        #expect(appliedSecond)

        // Open the first gate before any idle wait, so a broken cancel fails instead of hanging.
        await env.gates.open("restartable:first")
        let cancelled = await eventually {
            await env.harness.journal().contains { entry in
                if case .effectCancelled(.restartable("first")) = entry.event {
                    return true
                }
                return false
            }
        }
        #expect(cancelled)
        await env.harness.waitUntilIdle()

        let completedFirst = await env.harness.journal().contains { entry in
            if case .effectCompleted(.restartable("first"), _) = entry.event {
                return true
            }
            return false
        }
        #expect(completedFirst == false)
        #expect(await env.harness.state().log == ["restartable:second"])
    }

    @Test("debounce: a burst fires once, with the last value, only after the clock advances", arguments: PolicyRuntimeKind.allCases)
    func debounceCoalescesBurst(kind: PolicyRuntimeKind) async {
        let manual = ManualRuntimeClock()
        let env = makePolicyHarness(kind, clock: manual.clock)
        await env.gates.open("debounced:a")
        await env.gates.open("debounced:ab")
        await env.gates.open("debounced:abc")

        await env.harness.send(.start(.debounced("a")))
        await env.harness.send(.start(.debounced("ab")))
        await env.harness.send(.start(.debounced("abc")))
        await manual.waitForSleepers(count: 1)

        manual.advance(by: 0.2)
        await yieldMany()
        #expect(await env.gates.starts().isEmpty)
        #expect(await env.harness.state().log.isEmpty)

        manual.advance(by: 0.1)
        await env.harness.waitUntilIdle()

        #expect(manual.pendingSleeperCount == 0)
        #expect(await env.gates.starts() == ["debounced:abc"])
        #expect(await env.harness.state().log == ["debounced:abc"])
    }

    @Test("staleStrategy .drop discards feedback after a newer commit", arguments: PolicyRuntimeKind.allCases)
    func staleDropDiscards(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.staleDrop("x")))
        await env.gates.waitUntilStarted("staleDrop:x")
        await env.harness.send(.increment)
        await env.gates.open("staleDrop:x")
        await env.harness.waitUntilIdle()

        let droppedStale = await env.harness.journal().contains { entry in
            if case .effectDropped(.staleDrop("x"), .staleEpoch) = entry.event {
                return true
            }
            return false
        }
        #expect(droppedStale)
        #expect(await env.harness.state().counter == 1)
        #expect(await env.harness.state().log.isEmpty)
    }

    @Test("staleStrategy .drop keeps feedback when no newer commit happened", arguments: PolicyRuntimeKind.allCases)
    func staleDropKeepsCurrentEpoch(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.staleDrop("y")))
        await env.gates.open("staleDrop:y")
        await env.harness.waitUntilIdle()

        #expect(await env.harness.state().log == ["staleDrop:y"])
    }

    @Test("staleStrategy .accept keeps feedback after a newer commit", arguments: PolicyRuntimeKind.allCases)
    func staleAcceptKeeps(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.staleAccept("x")))
        await env.gates.waitUntilStarted("staleAccept:x")
        await env.harness.send(.increment)
        await env.harness.send(.increment)
        await env.gates.open("staleAccept:x")
        await env.harness.waitUntilIdle()

        #expect(await env.harness.state().counter == 2)
        #expect(await env.harness.state().log == ["staleAccept:x"])
    }

    @Test("mapEffectError routes a failure back as an intent", arguments: PolicyRuntimeKind.allCases)
    func mapEffectErrorRoutesIntent(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.failing("boom")))
        await env.harness.waitUntilIdle()

        let failed = await env.harness.journal().contains { entry in
            if case .effectFailed(.failing("boom"), _) = entry.event {
                return true
            }
            return false
        }
        #expect(failed)
        #expect(await env.harness.state().log == ["failed:boom"])
    }

    @Test("waitUntilIdle suspends until running effects and their feedback settle", arguments: PolicyRuntimeKind.allCases)
    func waitUntilIdleWaitsForEffects(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)
        let flag = IdleFlag()

        await env.harness.send(.start(.queued("A")))
        await env.harness.send(.start(.queued("B")))
        await env.gates.waitUntilStarted("queued:A")

        let harness = env.harness
        let waiter = Task { @MainActor in
            await harness.waitUntilIdle()
            flag.isIdle = true
        }
        await yieldMany()
        #expect(flag.isIdle == false)

        await env.gates.open("queued:A")
        await env.gates.waitUntilStarted("queued:B")
        await yieldMany()
        #expect(flag.isIdle == false)

        await env.gates.open("queued:B")
        await waiter.value

        #expect(flag.isIdle)
        #expect(await env.harness.state().log == ["queued:A", "queued:B"])
    }

    @Test("shutdown cancels running effects and ignores later intents", arguments: PolicyRuntimeKind.allCases)
    func shutdownCancelsAndStops(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.longRunning("job")))
        await env.gates.waitUntilStarted("longRunning:job")
        await env.harness.shutdown()

        let cancelled = await eventually { await env.gates.cancelled() == ["longRunning:job"] }
        #expect(cancelled)

        await env.harness.send(.increment)
        await env.harness.waitUntilIdle()
        #expect(await env.harness.state().counter == 0)
        #expect(await env.harness.state().log.isEmpty)
    }

    @Test("Parent scope shutdown cancels effects of the owner's scope", arguments: PolicyRuntimeKind.allCases)
    func parentScopeShutdownCancels(kind: PolicyRuntimeKind) async {
        let parent = RuntimeScope.root()
        let child = await parent.makeChild()
        let env = makePolicyHarness(kind, scope: child)

        await env.harness.send(.start(.longRunning("scoped")))
        await env.gates.waitUntilStarted("longRunning:scoped")
        await parent.shutdown()

        let cancelled = await eventually { await env.gates.cancelled() == ["longRunning:scoped"] }
        #expect(cancelled)
    }

    // MARK: Idle waiting across replacement and feedback (2.2.1)

    @available(iOS 16.0, macOS 13.0, *)
    @Test(
        "waitUntilIdle does not return while a restartable effect is replaced",
        .timeLimit(.minutes(1)),
        arguments: PolicyRuntimeKind.allCases
    )
    func waitUntilIdleSpansRestartableReplacement(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)

        await env.harness.send(.start(.restartable("first")))
        await env.gates.waitUntilStarted("restartable:first")
        let waiter = startIdleWaiter(env.harness)
        await settle()
        #expect(waiter.isIdle == false)

        await env.harness.send(.start(.restartable("second")))
        await env.gates.waitUntilStarted("restartable:second")
        await settle()
        #expect(waiter.isIdle == false)

        await env.gates.open("restartable:first")
        await settle()
        #expect(waiter.isIdle == false)

        await env.gates.open("restartable:second")
        let returned = await eventually { waiter.isIdle }
        #expect(returned)
        #expect(await env.harness.state().log == ["restartable:second"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test(
        "waitUntilIdle does not return while a debounce timer is replaced",
        .timeLimit(.minutes(1)),
        arguments: PolicyRuntimeKind.allCases
    )
    func waitUntilIdleSpansDebounceReplacement(kind: PolicyRuntimeKind) async {
        let manual = ManualRuntimeClock()
        let env = makePolicyHarness(kind, clock: manual.clock)

        await env.harness.send(.start(.debounced("a")))
        await manual.waitForSleepers(count: 1)
        let waiter = startIdleWaiter(env.harness)
        await settle()
        #expect(waiter.isIdle == false)

        await env.harness.send(.start(.debounced("b")))
        await settle()
        #expect(waiter.isIdle == false)

        await manual.waitForSleepers(count: 1)
        manual.advance(by: 0.3)
        await env.gates.waitUntilStarted("debounced:b")
        await settle()
        #expect(waiter.isIdle == false)

        await env.gates.open("debounced:b")
        let returned = await eventually { waiter.isIdle }
        #expect(returned)
        #expect(await env.gates.starts() == ["debounced:b"])
        #expect(await env.harness.state().log == ["debounced:b"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test(
        "waitUntilIdle waits for an effect scheduled by another effect's feedback",
        .timeLimit(.minutes(1)),
        arguments: PolicyRuntimeKind.allCases, FollowUpPolicy.allCases
    )
    func waitUntilIdleSpansFeedbackFollowUp(kind: PolicyRuntimeKind, policy: FollowUpPolicy) async {
        let env = makePolicyHarness(kind)
        let followUp = policy.effect("B")

        await env.harness.send(.start(.then(.concurrent("A"), next: followUp)))
        await env.gates.waitUntilStarted("concurrent:A")
        let waiter = startIdleWaiter(env.harness)
        await settle()
        #expect(waiter.isIdle == false)

        await env.gates.open("concurrent:A")
        await env.gates.waitUntilStarted(followUp.label)
        await settle()
        #expect(waiter.isIdle == false)
        #expect(await env.harness.state().log == ["concurrent:A"])

        await env.gates.open(followUp.label)
        let returned = await eventually { waiter.isIdle }
        #expect(returned)
        #expect(await env.harness.state().log == ["concurrent:A", followUp.label])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test(
        "waitUntilIdle waits for a debounce armed by another effect's feedback",
        .timeLimit(.minutes(1)),
        arguments: PolicyRuntimeKind.allCases
    )
    func waitUntilIdleSpansFeedbackDebounce(kind: PolicyRuntimeKind) async {
        let manual = ManualRuntimeClock()
        let env = makePolicyHarness(kind, clock: manual.clock)

        await env.harness.send(.start(.then(.concurrent("A"), next: .debounced("B"))))
        await env.gates.waitUntilStarted("concurrent:A")
        let waiter = startIdleWaiter(env.harness)
        await env.gates.open("concurrent:A")
        await manual.waitForSleepers(count: 1)
        await settle()
        #expect(waiter.isIdle == false)
        #expect(await env.harness.state().log == ["concurrent:A"])

        manual.advance(by: 0.3)
        await env.gates.waitUntilStarted("debounced:B")
        await settle()
        #expect(waiter.isIdle == false)

        await env.gates.open("debounced:B")
        let returned = await eventually { waiter.isIdle }
        #expect(returned)
        #expect(await env.harness.state().log == ["concurrent:A", "debounced:B"])
    }

    // MARK: Key release before feedback (2.2.1)

    @available(iOS 16.0, macOS 13.0, *)
    @Test(
        "dropIfRunning: a same-key effect scheduled by feedback runs; a concurrent submit is still dropped",
        .timeLimit(.minutes(1)),
        arguments: PolicyRuntimeKind.allCases
    )
    func dropIfRunningFeedbackFollowUpRuns(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)
        await env.gates.open("dropIfRunning:second")
        await env.gates.open("dropIfRunning:intruder")

        await env.harness.send(.start(.then(.dropIfRunning("first"), next: .dropIfRunning("second"))))
        await env.gates.waitUntilStarted("dropIfRunning:first")
        await env.harness.send(.start(.dropIfRunning("intruder")))
        #expect(await env.harness.journal().contains(where: dropped(.dropIfRunning("intruder"), .alreadyRunning)))

        await env.gates.open("dropIfRunning:first")
        let applied = await eventually {
            await env.harness.state().log == ["dropIfRunning:first", "dropIfRunning:second"]
        }
        #expect(applied)
        await env.harness.waitUntilIdle()

        let journal = await env.harness.journal()
        #expect(journal.contains(where: dropped(.dropIfRunning("second"), .alreadyRunning)) == false)
        #expect(await env.gates.starts() == ["dropIfRunning:first", "dropIfRunning:second"])
        #expect(await env.harness.state().log == ["dropIfRunning:first", "dropIfRunning:second"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test(
        "restartable: a same-key effect scheduled by feedback runs and the finishing effect completes",
        .timeLimit(.minutes(1)),
        arguments: PolicyRuntimeKind.allCases
    )
    func restartableFeedbackFollowUpRuns(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)
        let first = PolicyFeature.Effect.then(.restartable("first"), next: .restartable("second"))
        await env.gates.open("restartable:first")
        await env.gates.open("restartable:second")

        await env.harness.send(.start(first))
        let applied = await eventually {
            await env.harness.state().log == ["restartable:first", "restartable:second"]
        }
        #expect(applied)
        await env.harness.waitUntilIdle()

        let journal = await env.harness.journal()
        #expect(journal.contains(where: completed(first)))
        #expect(journal.contains(where: cancelled(first)) == false)
        #expect(journal.contains(where: completed(.restartable("second"))))
        #expect(await env.gates.starts() == ["restartable:first", "restartable:second"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test(
        "mapEffectError: a same-key dropIfRunning effect scheduled by the mapped intent runs",
        .timeLimit(.minutes(1)),
        arguments: PolicyRuntimeKind.allCases
    )
    func mapEffectErrorDropIfRunningFollowUpRuns(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)
        let failing = PolicyFeature.Effect.failingThen(.dropIfRunning("first"), next: .dropIfRunning("second"))
        await env.gates.open("dropIfRunning:first")
        await env.gates.open("dropIfRunning:second")

        await env.harness.send(.start(failing))
        let applied = await eventually { await env.harness.state().log == ["dropIfRunning:second"] }
        #expect(applied)
        await env.harness.waitUntilIdle()

        let journal = await env.harness.journal()
        #expect(journal.contains(where: failed(failing)))
        #expect(journal.contains(where: dropped(.dropIfRunning("second"), .alreadyRunning)) == false)
        #expect(await env.gates.starts() == ["dropIfRunning:first", "dropIfRunning:second"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test(
        "mapEffectError: a same-key restartable effect scheduled by the mapped intent runs",
        .timeLimit(.minutes(1)),
        arguments: PolicyRuntimeKind.allCases
    )
    func mapEffectErrorRestartableFollowUpRuns(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)
        let failing = PolicyFeature.Effect.failingThen(.restartable("first"), next: .restartable("second"))
        await env.gates.open("restartable:first")
        await env.gates.open("restartable:second")

        await env.harness.send(.start(failing))
        let applied = await eventually { await env.harness.state().log == ["restartable:second"] }
        #expect(applied)
        await env.harness.waitUntilIdle()

        let journal = await env.harness.journal()
        #expect(journal.contains(where: failed(failing)))
        #expect(journal.contains(where: cancelled(failing)) == false)
        #expect(journal.contains(where: completed(.restartable("second"))))
        #expect(await env.gates.starts() == ["restartable:first", "restartable:second"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test(
        "queue: a same-key effect scheduled by feedback runs after the effects already queued",
        .timeLimit(.minutes(1)),
        arguments: PolicyRuntimeKind.allCases
    )
    func queueFeedbackFollowUpKeepsLaneOrder(kind: PolicyRuntimeKind) async {
        let env = makePolicyHarness(kind)
        await env.gates.open("queued:B")
        await env.gates.open("queued:C")

        await env.harness.send(.start(.then(.queued("A"), next: .queued("B"))))
        await env.gates.waitUntilStarted("queued:A")
        await env.harness.send(.start(.queued("C")))
        await yieldMany()
        #expect(await env.gates.starts() == ["queued:A"])

        await env.gates.open("queued:A")
        let applied = await eventually { await env.harness.state().log.count == 3 }
        #expect(applied)
        await env.harness.waitUntilIdle()

        #expect(await env.gates.starts() == ["queued:A", "queued:C", "queued:B"])
        #expect(await env.harness.state().log == ["queued:A", "queued:C", "queued:B"])
    }
}

// MARK: - FeatureObservableStore synchronous loop

/// Store-only guarantees: synchronous reduce on the main actor, output/state ordering,
/// re-entrancy, cancellation of handlers, and deallocation.
@Suite("FeatureObservableStore synchronous loop", .serialized)
@MainActor
struct FeatureObservableStoreSyncTests {

    @available(iOS 16.0, macOS 13.0, *)
    @Test("send updates state synchronously, before returning")
    func sendIsSynchronous() {
        let store = makeStore(gates: PolicyGates())

        store.send(.increment)
        #expect(store.state.counter == 1)
        #expect(store.epoch == 1)

        store.send(.increment)
        store.send(.increment)
        #expect(store.state.counter == 3)
        #expect(store.epoch == 3)
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("Each reduce publishes its state, then its outputs, in reduce order")
    func outputsFollowStateInReduceOrder() {
        let store = makeStore(gates: PolicyGates())
        var events: [String] = []
        let stateSink = store.$state.dropFirst().sink { events.append("state:\($0.counter)") }
        let outputSink = store.onOutput { output in
            events.append("output:\(output.label)@\(store.state.counter)")
        }

        store.send(.incrementAndEmit("a"))
        #expect(events == ["state:1", "output:a@1"])

        store.send(.incrementAndEmit("b"))
        #expect(events == ["state:1", "output:a@1", "state:2", "output:b@2"])

        stateSink.cancel()
        outputSink.cancel()
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("Effect feedback is applied on the main actor in completion order")
    func feedbackOrdering() async {
        let gates = PolicyGates()
        let store = makeStore(gates: gates)
        var outputs: [String] = []
        let sink = store.onOutput { output in
            #expect(Thread.isMainThread)
            outputs.append("\(output.label)@\(store.state.log.joined(separator: ","))")
        }

        store.send(.start(.concurrent("A")))
        store.send(.start(.concurrent("B")))
        store.send(.start(.concurrent("C")))
        await gates.waitUntilStarted("concurrent:A")
        await gates.waitUntilStarted("concurrent:B")
        await gates.waitUntilStarted("concurrent:C")

        await gates.open("concurrent:C")
        #expect(await eventually { store.state.log == ["concurrent:C"] })
        await gates.open("concurrent:A")
        #expect(await eventually { store.state.log == ["concurrent:C", "concurrent:A"] })
        await gates.open("concurrent:B")
        await store.waitUntilIdle()

        #expect(store.state.log == ["concurrent:C", "concurrent:A", "concurrent:B"])
        #expect(outputs == [
            "concurrent:C@concurrent:C",
            "concurrent:A@concurrent:C,concurrent:A",
            "concurrent:B@concurrent:C,concurrent:A,concurrent:B",
        ])
        sink.cancel()
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("A late reply from a restartable effect never reaches published state")
    func restartableLateReplyNeverPublished() async {
        let gates = PolicyGates()
        let store = makeStore(gates: gates)
        var published: [[String]] = []
        let sink = store.$state.sink { published.append($0.log) }

        store.send(.start(.restartable("first")))
        await gates.waitUntilStarted("restartable:first")
        await gates.open("restartable:second")
        store.send(.start(.restartable("second")))
        #expect(await eventually { store.state.log == ["restartable:second"] })

        await gates.open("restartable:first")
        let cancelled = await eventually {
            store.journalSnapshot().contains { entry in
                if case .effectCancelled(.restartable("first")) = entry.event {
                    return true
                }
                return false
            }
        }
        await store.waitUntilIdle()

        #expect(cancelled)
        #expect(store.state.log == ["restartable:second"])
        #expect(published.allSatisfy { !$0.contains("restartable:first") })
        sink.cancel()
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("A debounce timer replaced after it fired, but before it ran, does not launch its effect")
    func firedDebounceTimerReplacedBeforeRunning() async {
        let manual = ManualRuntimeClock()
        let gates = PolicyGates()
        await gates.open("debounced:a")
        await gates.open("debounced:b")
        let store = FeatureObservableStore<PolicyFeature>(
            dependencies: .init(gates: gates),
            configuration: RuntimeConfiguration(clock: manual.clock),
            effectExecutor: PolicyFeature.execute
        )

        store.send(.start(.debounced("a")))
        await manual.waitForSleepers(count: 1)
        // Timer "a" fires, but cannot reach the main actor before this turn ends; the next
        // submission replaces it in the same turn.
        manual.advance(by: 0.3)
        store.send(.start(.debounced("b")))

        await manual.waitForSleepers(count: 1)
        manual.advance(by: 0.3)
        let appliedB = await eventually { store.state.log == ["debounced:b"] }
        await store.waitUntilIdle()

        #expect(appliedB)
        #expect(await gates.starts() == ["debounced:b"])
        #expect(store.state.log == ["debounced:b"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("A send from an output handler is published after the current delivery, in reduce order")
    func reentrantSendKeepsOrder() {
        let store = makeStore(gates: PolicyGates())
        var events: [String] = []
        let stateSink = store.$state.dropFirst().sink { events.append("state:\($0.counter)") }
        let outputSink = store.onOutput { output in
            events.append("output:\(output.label)@\(store.state.counter)")
            if output.label == "a" {
                store.send(.increment)
            }
        }

        store.send(.emit(["a", "b"]))

        #expect(store.state.counter == 1)
        #expect(events == ["output:a@0", "output:b@0", "state:1"])
        stateSink.cancel()
        outputSink.cancel()
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("Cancelling an onOutput subscription stops delivery immediately")
    func onOutputCancellation() {
        let store = makeStore(gates: PolicyGates())
        var received: [String] = []
        let subscription = store.onOutput { received.append($0.label) }

        store.send(.emit(["one"]))
        subscription.cancel()
        store.send(.emit(["two"]))

        #expect(received == ["one"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("Deallocating the store cancels its effects and does not leak")
    func deinitCancelsEffects() async {
        let gates = PolicyGates()
        weak var weakStore: FeatureObservableStore<PolicyFeature>?

        do {
            let store = makeStore(gates: gates)
            store.send(.start(.longRunning("leak")))
            store.send(.start(.restartable("held")))
            await gates.waitUntilStarted("longRunning:leak")
            await gates.waitUntilStarted("restartable:held")
            weakStore = store
        }

        #expect(weakStore == nil)
        let cancelled = await eventually { await gates.cancelled() == ["longRunning:leak"] }
        #expect(cancelled)
    }

    @available(iOS 16.0, macOS 13.0, *)
    private func makeStore(gates: PolicyGates) -> FeatureObservableStore<PolicyFeature> {
        FeatureObservableStore(
            dependencies: .init(gates: gates),
            configuration: RuntimeConfiguration(clock: .immediate),
            effectExecutor: PolicyFeature.execute
        )
    }
}

// MARK: - Harness

@MainActor
private protocol PolicyHarness: AnyObject {
    func send(_ intent: PolicyFeature.Intent) async
    func state() async -> PolicyFeature.State
    func waitUntilIdle() async
    func shutdown() async
    func journal() async -> [RuntimeJournalEntry<PolicyFeature.Intent, PolicyFeature.Effect>]
}

@MainActor
private final class ActorRuntimeHarness: PolicyHarness {
    let runtime: FeatureRuntime<PolicyFeature>

    init(runtime: FeatureRuntime<PolicyFeature>) {
        self.runtime = runtime
    }

    func send(_ intent: PolicyFeature.Intent) async {
        await runtime.send(intent)
    }

    func state() async -> PolicyFeature.State {
        await runtime.currentState()
    }

    func waitUntilIdle() async {
        await runtime.waitUntilIdle()
    }

    func shutdown() async {
        await runtime.shutdown()
    }

    func journal() async -> [RuntimeJournalEntry<PolicyFeature.Intent, PolicyFeature.Effect>] {
        await runtime.journalSnapshot()
    }
}

@available(iOS 16.0, macOS 13.0, *)
@MainActor
private final class ObservableStoreHarness: PolicyHarness {
    let store: FeatureObservableStore<PolicyFeature>

    init(store: FeatureObservableStore<PolicyFeature>) {
        self.store = store
    }

    func send(_ intent: PolicyFeature.Intent) async {
        store.send(intent)
    }

    func state() async -> PolicyFeature.State {
        store.state
    }

    func waitUntilIdle() async {
        await store.waitUntilIdle()
    }

    func shutdown() async {
        await store.shutdown()
    }

    func journal() async -> [RuntimeJournalEntry<PolicyFeature.Intent, PolicyFeature.Effect>] {
        store.journalSnapshot()
    }
}

private struct PolicyEnvironment {
    let harness: any PolicyHarness
    let gates: PolicyGates
}

@MainActor
private func makePolicyHarness(
    _ kind: PolicyRuntimeKind,
    clock: RuntimeClock = .immediate,
    scope: RuntimeScope = RuntimeScope.root()
) -> PolicyEnvironment {
    let gates = PolicyGates()
    let configuration = RuntimeConfiguration(clock: clock)

    switch kind {
    case .actorRuntime:
        let runtime = FeatureRuntime<PolicyFeature>(
            dependencies: .init(gates: gates),
            scope: scope,
            configuration: configuration,
            effectExecutor: PolicyFeature.execute
        )
        return PolicyEnvironment(harness: ActorRuntimeHarness(runtime: runtime), gates: gates)

    case .observableStore:
        guard #available(iOS 16.0, macOS 13.0, *) else {
            preconditionFailure("FeatureObservableStore requires iOS 16")
        }
        let store = FeatureObservableStore<PolicyFeature>(
            dependencies: .init(gates: gates),
            scope: scope,
            configuration: configuration,
            effectExecutor: PolicyFeature.execute
        )
        return PolicyEnvironment(harness: ObservableStoreHarness(store: store), gates: gates)
    }
}

@MainActor
private final class IdleFlag {
    var isIdle = false
}

/// Starts a task that waits until idle, then sets the returned flag.
@MainActor
private func startIdleWaiter(_ harness: any PolicyHarness) -> IdleFlag {
    let flag = IdleFlag()
    Task { @MainActor in
        await harness.waitUntilIdle()
        flag.isIdle = true
    }
    return flag
}

/// Lets pending tasks (an idle waiter that was resumed, effect hops) run before a negative check.
private func settle() async {
    await yieldMany()
    try? await Task.sleep(nanoseconds: 10_000_000)
    await yieldMany()
}

private typealias PolicyJournalEntry = RuntimeJournalEntry<PolicyFeature.Intent, PolicyFeature.Effect>

private func dropped(_ effect: PolicyFeature.Effect, _ reason: PolicyDropReason) -> (PolicyJournalEntry) -> Bool {
    { entry in
        if case .effectDropped(effect, reason) = entry.event {
            return true
        }
        return false
    }
}

private func completed(_ effect: PolicyFeature.Effect) -> (PolicyJournalEntry) -> Bool {
    { entry in
        if case .effectCompleted(effect, _) = entry.event {
            return true
        }
        return false
    }
}

private func cancelled(_ effect: PolicyFeature.Effect) -> (PolicyJournalEntry) -> Bool {
    { entry in
        if case .effectCancelled(effect) = entry.event {
            return true
        }
        return false
    }
}

private func failed(_ effect: PolicyFeature.Effect) -> (PolicyJournalEntry) -> Bool {
    { entry in
        if case .effectFailed(effect, _) = entry.event {
            return true
        }
        return false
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

/// Records effect starts and holds each effect until its gate opens.
///
/// `pass` ignores task cancellation on purpose, so a cancelled effect still returns feedback
/// and tests can prove the engine discards it. `hold` honours cancellation and records it.
private actor PolicyGates {
    private var started: [String] = []
    private var opened: Set<String> = []
    private var cancelledLabels: [String] = []
    private var blocked: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var held: [String: CheckedContinuation<Void, Error>] = [:]
    private var startWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func pass(_ label: String) async {
        recordStart(label)

        guard !opened.contains(label) else {
            return
        }

        await withCheckedContinuation { continuation in
            blocked[label, default: []].append(continuation)
        }
    }

    func hold(_ label: String) async throws {
        recordStart(label)

        if cancelledLabels.contains(label) {
            throw CancellationError()
        }

        try await withCheckedThrowingContinuation { continuation in
            held[label] = continuation
        }
    }

    func cancelHold(_ label: String) {
        cancelledLabels.append(label)
        held.removeValue(forKey: label)?.resume(throwing: CancellationError())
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

    func cancelled() -> [String] {
        cancelledLabels
    }

    private func recordStart(_ label: String) {
        started.append(label)
        startWaiters.removeValue(forKey: label)?.forEach { $0.resume() }
    }
}

private enum PolicyTestError: Error {
    case expected
}

/// One effect per policy / stale strategy, all gated by `PolicyGates`.
private struct PolicyFeature: FeatureSpec {
    struct State: Equatable, Sendable {
        var counter = 0
        var log: [String] = []
    }

    enum Intent: Sendable {
        case increment
        case incrementAndEmit(String)
        case emit([String])
        case start(Effect)
        case applied(String)
        case failed(String)
    }

    enum Effect: Hashable, Sendable {
        case concurrent(String)
        case latest(String)
        case queued(String)
        case dropIfRunning(String)
        case restartable(String)
        case debounced(String)
        case staleDrop(String)
        case staleAccept(String)
        case failing(String)
        case longRunning(String)
        /// Runs `first`'s gate with `first`'s policy; feedback applies `first`, then starts `next`.
        indirect case then(Effect, next: Effect)
        /// Runs `first`'s gate with `first`'s policy, then fails; the error maps to starting `next`.
        indirect case failingThen(Effect, next: Effect)

        var label: String {
            switch self {
            case .concurrent(let value): return "concurrent:\(value)"
            case .latest(let value): return "latest:\(value)"
            case .queued(let value): return "queued:\(value)"
            case .dropIfRunning(let value): return "dropIfRunning:\(value)"
            case .restartable(let value): return "restartable:\(value)"
            case .debounced(let value): return "debounced:\(value)"
            case .staleDrop(let value): return "staleDrop:\(value)"
            case .staleAccept(let value): return "staleAccept:\(value)"
            case .failing(let value): return "failing:\(value)"
            case .longRunning(let value): return "longRunning:\(value)"
            case .then(let first, _), .failingThen(let first, _): return first.label
            }
        }
    }

    struct Output: Equatable, Sendable {
        let label: String
    }

    struct Dependencies: Sendable {
        let gates: PolicyGates
    }

    static var initialState: State {
        .init()
    }

    static let execute: FeatureEffectExecutor<PolicyFeature> = { effect, dependencies in
        switch effect {
        case .failing:
            throw PolicyTestError.expected
        case .then(let first, let next):
            await dependencies.gates.pass(first.label)
            return .init(intents: [.applied(first.label), .start(next)])
        case .failingThen(let first, _):
            await dependencies.gates.pass(first.label)
            throw PolicyTestError.expected
        case .longRunning:
            let gates = dependencies.gates
            let label = effect.label
            try await withTaskCancellationHandler {
                try await gates.hold(label)
            } onCancel: {
                Task { await gates.cancelHold(label) }
            }
            return .init(intents: [.applied(label)])
        default:
            await dependencies.gates.pass(effect.label)
            return .init(intents: [.applied(effect.label)])
        }
    }

    static func reduce(state: inout State, intent: Intent) -> ReduceResult<Effect, Output> {
        switch intent {
        case .increment:
            state.counter += 1
            return .none
        case .incrementAndEmit(let label):
            state.counter += 1
            return .init(outputs: [Output(label: label)])
        case .emit(let labels):
            return .init(outputs: labels.map(Output.init(label:)))
        case .start(let effect):
            return .init(effects: [effect])
        case .applied(let label):
            state.log.append(label)
            return .init(outputs: [Output(label: label)])
        case .failed(let label):
            state.log.append("failed:\(label)")
            return .none
        }
    }

    static func policy(for effect: Effect) -> EffectPolicy {
        switch effect {
        case .concurrent, .staleDrop, .staleAccept, .failing, .longRunning:
            return .concurrent
        case .latest:
            return .latest("latest")
        case .queued:
            return .queue("queue")
        case .dropIfRunning:
            return .dropIfRunning("drop")
        case .restartable:
            return .restartable("restart")
        case .debounced:
            return .debounce("debounce", 0.3)
        case .then(let first, _), .failingThen(let first, _):
            return policy(for: first)
        }
    }

    static func staleStrategy(for effect: Effect) -> StaleEffectStrategy {
        switch effect {
        case .staleDrop:
            return .drop
        default:
            return .accept
        }
    }

    static func mapEffectError(_ error: any Error, effect: Effect) -> Intent? {
        switch effect {
        case .failing(let label):
            return .failed(label)
        case .failingThen(_, let next):
            return .start(next)
        default:
            return nil
        }
    }
}
