import Combine
import ConstruktKit
import Foundation

/// Main-actor, `ObservableObject` front for a `FeatureSpec`, intended for SwiftUI hosts.
///
/// Since 2.2.0 the store runs the feature loop itself on the main actor, using the same
/// engine as `FeatureRuntime` (same policies, stale handling, error mapping and journal):
/// - `send(_:)` reduces **synchronously**: when it returns, `state` holds the new state and the
///   reducer's outputs have been delivered to `onOutput(_:)` handlers and `outputs` streams.
///   Effects are scheduled afterwards.
/// - Effect feedback (outputs, then intents) is applied on the main actor in completion order.
/// - For every reduce, the new `state` is published before that reduce's outputs, so an output
///   handler always sees the state of the reduce that produced the output. Equal consecutive
///   states are not re-published.
/// - A `send(_:)` made from inside a store callback (an `onOutput` handler, a `$state` sink) is
///   reduced right away but published after the delivery in progress, in reduce order, before
///   the outermost call returns.
/// - Deallocating the store cancels its running effects.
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
    private struct OutputHandler {
        let subscription: OutputSubscription
        let handler: @MainActor (F.Output) -> Void
    }

    /// Latest committed state. Updated synchronously by `send(_:)`.
    @Published public private(set) var state: F.State

    /// Removed in 2.2.0: the store no longer runs on a `FeatureRuntime`.
    @available(
        *,
        unavailable,
        message: "FeatureObservableStore runs its own main-actor loop since 2.2.0. Use state, epoch and journalSnapshot() on the store."
    )
    public nonisolated var runtime: FeatureRuntime<F> {
        fatalError("FeatureObservableStore.runtime is unavailable since 2.2.0")
    }

    private nonisolated let tasks: FeatureEngineTasks
    private nonisolated let scope: RuntimeScope
    private let engine: FeatureEngine<F>

    private var outputHandlers: [OutputHandler] = []
    private var outputContinuations: [UUID: AsyncStream<F.Output>.Continuation] = [:]
    private var isDelivering = false
    private var isShutDown = false

    public init(
        initialState: F.State = F.initialState,
        dependencies: F.Dependencies,
        scope: RuntimeScope = RuntimeScope.root(),
        configuration: RuntimeConfiguration = .init(),
        effectExecutor: @escaping FeatureEffectExecutor<F>
    ) {
        let engine = FeatureEngine<F>(
            initialState: initialState,
            dependencies: dependencies,
            scope: scope,
            configuration: configuration,
            effectExecutor: effectExecutor
        )

        self.state = initialState
        self.engine = engine
        self.tasks = engine.tasks
        self.scope = scope
    }

    deinit {
        tasks.cancelAll()
        let scope = self.scope
        Task {
            await scope.shutdown()
        }
    }

    /// Monotonic commit counter; increases by one per reduced intent.
    public var epoch: UInt64 {
        engine.epoch
    }

    /// Bounded copy of the journal (intents, commits, outputs, effect lifecycle).
    public func journalSnapshot() -> [RuntimeJournalEntry<F.Intent, F.Effect>] {
        engine.journalSnapshot()
    }

    /// Reduces the intent synchronously, publishes `state`, delivers the reducer's outputs, then
    /// schedules its effects. No-op after `shutdown()`.
    public func send(_ intent: F.Intent) {
        guard !isShutDown else {
            return
        }

        engine.send(intent, host: engineHost)
        deliverPendingEvents()
    }

    /// Sends an intent. The reduction is synchronous, so `state` reflects it when this returns
    /// (effects it scheduled may still be running). Kept for source compatibility.
    public func sendAndWait(_ intent: F.Intent) async {
        send(intent)
    }

    /// Sends an intent and waits until every effect and its feedback has settled.
    ///
    /// Intended for tests and imperative hosts. Never returns while a `.debounce` timer is
    /// pending on a clock that does not advance.
    public func sendAndWaitUntilIdle(_ intent: F.Intent) async {
        guard !isShutDown else {
            return
        }

        send(intent)
        await waitUntilIdle()
    }

    /// Waits until no effect is running, queued, or debouncing, and `state` reflects all feedback.
    public func waitUntilIdle() async {
        guard !isShutDown else {
            return
        }

        if !engine.isIdle {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                engine.addIdleWaiter(continuation)
            }
        }
        deliverPendingEvents()
    }

    /// Calls `handler` synchronously on the main actor for every output published after this
    /// call, in order, right after the `state` of the reduce (or feedback) that produced it.
    ///
    /// Delivery stops when the returned `AnyCancellable` is cancelled or deallocated, or when the
    /// store shuts down. Keep the cancellable alive for as long as you need outputs.
    public func onOutput(_ handler: @escaping @MainActor (F.Output) -> Void) -> AnyCancellable {
        let subscription = OutputSubscription()
        guard !isShutDown else {
            subscription.cancel()
            return AnyCancellable {}
        }

        outputHandlers.append(OutputHandler(subscription: subscription, handler: handler))
        return AnyCancellable { [weak self] in
            subscription.cancel()
            Task { @MainActor in
                self?.removeCancelledHandlers()
            }
        }
    }

    /// Independent output subscription. Each access returns a new stream that receives
    /// outputs published after the access, in order. The stream finishes when the store shuts
    /// down.
    public var outputs: AsyncStream<F.Output> {
        let (stream, continuation) = AsyncStream<F.Output>.makeStream(bufferingPolicy: .unbounded)
        guard !isShutDown else {
            continuation.finish()
            return stream
        }

        let token = UUID()
        outputContinuations[token] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in
                self?.outputContinuations[token] = nil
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
        engine.shutdown()
        deliverPendingEvents()
        await scope.shutdown()
        finishOutputs()
        engine.resumeIdleWaitersIfNeeded()
    }

    private var engineHost: FeatureEngine<F>.Host {
        FeatureEngine<F>.Host(isolation: MainActor.shared) { [weak self] in
            await self?.deliverPendingEvents()
        }
    }

    /// Publishes pending engine events in commit order. Re-entrant calls (a callback that sends)
    /// return immediately; the outer loop picks up their events, which keeps reduce order.
    private func deliverPendingEvents() {
        guard !isDelivering else {
            return
        }

        isDelivering = true
        defer { isDelivering = false }

        var events = engine.takeEvents()
        while !events.isEmpty {
            for event in events {
                switch event {
                case .stateCommitted(let next):
                    if next != state {
                        state = next
                    }
                case .outputsPublished(let outputs):
                    outputs.forEach(publishOutput)
                }
            }
            events = engine.takeEvents()
        }
    }

    private func publishOutput(_ output: F.Output) {
        for entry in outputHandlers where entry.subscription.isActive {
            entry.handler(output)
        }

        for continuation in outputContinuations.values {
            continuation.yield(output)
        }
    }

    private func removeCancelledHandlers() {
        outputHandlers.removeAll { !$0.subscription.isActive }
    }

    private func finishOutputs() {
        outputHandlers.forEach { $0.subscription.cancel() }
        outputHandlers.removeAll()

        let continuations = outputContinuations.values
        outputContinuations.removeAll()
        continuations.forEach { $0.finish() }
    }
}

/// Thread-safe active flag for an `onOutput` handler, so cancelling from any thread stops
/// delivery immediately.
private final class OutputSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    func cancel() {
        lock.lock()
        active = false
        lock.unlock()
    }
}
