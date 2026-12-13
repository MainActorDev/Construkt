import Combine
import ConstruktKit
import Foundation

/// Main-actor, `ObservableObject` front for a `FeatureSpec`, intended for SwiftUI hosts.
///
/// Built directly on the `FeatureRuntime` actor:
/// - `send(_:)` is fire-and-forget; intents reach the reducer in call order.
/// - `state` is published on the main actor, in commit order (equal consecutive states are
///   not re-published).
/// - `outputs` hands out an independent `AsyncStream` per access; each subscriber receives
///   every output published after it subscribed, in order (unbounded buffer).
/// - `sendAndWaitUntilIdle(_:)` returns once the intent and all resulting effect feedback
///   have settled *and* `state` reflects the runtime's final state.
///
/// All members are `@MainActor`, so it can be used from Swift 6 language mode with complete
/// concurrency checking without sending the store across isolation domains.
///
/// ```swift
/// @StateObject var store = FeatureObservableStore<Counter>(
///     dependencies: .live,
///     effectExecutor: Counter.execute
/// )
/// ```
@available(iOS 16.0, macOS 13.0, *)
@MainActor
public final class FeatureObservableStore<F: FeatureSpec>: ObservableObject {
    private struct IntentEnvelope: Sendable {
        let intent: F.Intent?
        let processed: CheckedContinuation<Void, Never>?
    }

    private struct EpochWaiter {
        let epoch: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    /// Latest committed state, delivered on the main actor in order.
    @Published public private(set) var state: F.State

    /// Underlying runtime (journal, epochs, low-level access).
    public nonisolated let runtime: FeatureRuntime<F>

    private nonisolated let intentContinuation: AsyncStream<IntentEnvelope>.Continuation

    private var deliveredEpoch: UInt64 = 0
    private var epochWaiters: [EpochWaiter] = []
    private var outputContinuations: [UUID: AsyncStream<F.Output>.Continuation] = [:]
    private var isShutDown = false

    public init(
        initialState: F.State = F.initialState,
        dependencies: F.Dependencies,
        scope: RuntimeScope = RuntimeScope.root(),
        configuration: RuntimeConfiguration = .init(),
        effectExecutor: @escaping FeatureEffectExecutor<F>
    ) {
        let runtime = FeatureRuntime<F>(
            initialState: initialState,
            dependencies: dependencies,
            scope: scope,
            configuration: configuration,
            effectExecutor: effectExecutor
        )
        let (intentStream, intentContinuation) = AsyncStream<IntentEnvelope>.makeStream(
            bufferingPolicy: .unbounded
        )

        self.state = initialState
        self.runtime = runtime
        self.intentContinuation = intentContinuation

        let skipsInitialState = configuration.emitsInitialStateOnSubscription
        Task { [weak self] in
            let states = await runtime.stateStream(bufferingPolicy: .unbounded)
            let outputs = await runtime.outputStream(bufferingPolicy: .unbounded)
            self?.startPumps(states: states, outputs: outputs, skipsInitialState: skipsInitialState)

            for await envelope in intentStream {
                if let intent = envelope.intent {
                    await runtime.send(intent)
                }
                envelope.processed?.resume()
            }
        }
    }

    deinit {
        intentContinuation.finish()
        let runtime = self.runtime
        Task {
            await runtime.shutdown()
        }
    }

    /// Fire-and-forget intent submission. Intents are reduced in call order.
    public func send(_ intent: F.Intent) {
        guard !isShutDown else {
            return
        }
        intentContinuation.yield(IntentEnvelope(intent: intent, processed: nil))
    }

    /// Sends an intent and waits until the reducer has processed it (effects it scheduled
    /// may still be running). `state` reflects at least that reduction when this returns.
    public func sendAndWait(_ intent: F.Intent) async {
        guard !isShutDown else {
            return
        }

        await enqueueAndWait(intent)
        await waitUntilStateDelivered()
    }

    /// Sends an intent, waits until the runtime is idle (all effects and their feedback
    /// settled), and until `state` reflects the final runtime state.
    ///
    /// Intended for tests and imperative hosts. Never returns while a `.debounce` timer is
    /// pending on a clock that does not advance.
    public func sendAndWaitUntilIdle(_ intent: F.Intent) async {
        guard !isShutDown else {
            return
        }

        await sendAndWait(intent)
        await waitUntilIdle()
    }

    /// Waits until every intent sent so far has been reduced, the runtime has no running,
    /// queued, or debouncing effect left, and `state` reflects the final runtime state.
    public func waitUntilIdle() async {
        guard !isShutDown else {
            return
        }

        await enqueueAndWait(nil)
        await runtime.waitUntilIdle()
        await waitUntilStateDelivered()
    }

    /// Independent output subscription. Each access returns a new stream that receives
    /// outputs published after the access, in order, on the main actor's delivery path.
    /// The stream finishes when the store shuts down.
    public var outputs: AsyncStream<F.Output> {
        let (stream, continuation) = AsyncStream<F.Output>.makeStream(bufferingPolicy: .unbounded)
        guard !isShutDown else {
            continuation.finish()
            return stream
        }

        let token = UUID()
        outputContinuations[token] = continuation
        continuation.onTermination = { [weak self] _ in
            guard let self else {
                return
            }
            Task { @MainActor in
                self.outputContinuations[token] = nil
            }
        }
        return stream
    }

    /// Stops intent processing, cancels running effects, and finishes output streams.
    public func shutdown() async {
        guard !isShutDown else {
            return
        }

        isShutDown = true
        intentContinuation.finish()
        await runtime.shutdown()
        finishOutputs()
        resumeEpochWaiters(force: true)
    }

    private func startPumps(
        states: AsyncStream<F.State>,
        outputs: AsyncStream<F.Output>,
        skipsInitialState: Bool
    ) {
        Task { [weak self] in
            var pendingInitial = skipsInitialState
            for await next in states {
                if pendingInitial {
                    pendingInitial = false
                    continue
                }
                guard let self else {
                    return
                }
                self.applyState(next)
            }
        }

        Task { [weak self] in
            for await output in outputs {
                guard let self else {
                    return
                }
                self.publishOutput(output)
            }
            self?.finishOutputs()
        }
    }

    private func enqueueAndWait(_ intent: F.Intent?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let result = intentContinuation.yield(IntentEnvelope(intent: intent, processed: continuation))
            if case .terminated = result {
                continuation.resume()
            }
        }
    }

    private func applyState(_ next: F.State) {
        deliveredEpoch &+= 1
        if next != state {
            state = next
        }
        resumeEpochWaiters(force: false)
    }

    private func publishOutput(_ output: F.Output) {
        for continuation in outputContinuations.values {
            continuation.yield(output)
        }
    }

    private func finishOutputs() {
        let continuations = outputContinuations.values
        outputContinuations.removeAll()
        continuations.forEach { $0.finish() }
    }

    private func waitUntilStateDelivered() async {
        let targetEpoch = await runtime.currentEpoch()
        guard !isShutDown, deliveredEpoch < targetEpoch else {
            return
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            epochWaiters.append(.init(epoch: targetEpoch, continuation: continuation))
        }
    }

    private func resumeEpochWaiters(force: Bool) {
        let ready = epochWaiters.filter { force || $0.epoch <= deliveredEpoch }
        epochWaiters.removeAll { force || $0.epoch <= deliveredEpoch }
        ready.forEach { $0.continuation.resume() }
    }
}
