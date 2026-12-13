import Foundation

/// Actor-backed runtime that executes a `FeatureSpec` deterministically.
///
/// Guarantees:
/// - Reducer (`FeatureSpec.reduce`) runs serially on actor isolation.
/// - Effects are scheduled using explicit `EffectPolicy`.
/// - State commits are versioned by monotonic `epoch`.
/// - Stale / superseded effect feedback can be dropped safely.
/// - Task lifecycle is tied to `RuntimeScope` for deterministic teardown.
///
/// The loop itself (reduce, policies, journal, idle tracking) lives in `FeatureEngine`, which
/// `FeatureObservableStore` shares; this actor owns one engine and publishes its states and
/// outputs to `AsyncStream` subscribers.
public actor FeatureRuntime<F: FeatureSpec> {
    private let engine: FeatureEngine<F>
    private let configuration: RuntimeConfiguration
    private let scope: RuntimeScope
    private nonisolated let tasks: FeatureEngineTasks

    private var stateContinuations: [UUID: AsyncStream<F.State>.Continuation] = [:]
    private var outputContinuations: [UUID: AsyncStream<F.Output>.Continuation] = [:]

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

        self.engine = engine
        self.tasks = engine.tasks
        self.scope = scope
        self.configuration = configuration
    }

    deinit {
        tasks.cancelAll()
        let localScope = scope
        Task {
            await localScope.shutdown()
        }
    }

    /// Returns current committed state.
    public func currentState() -> F.State {
        engine.state
    }

    /// Returns current state epoch.
    public func currentEpoch() -> UInt64 {
        engine.epoch
    }

    /// Returns a bounded snapshot of runtime journal entries.
    public func journalSnapshot() -> [RuntimeJournalEntry<F.Intent, F.Effect>] {
        engine.journalSnapshot()
    }

    /// Subscribes to state updates.
    ///
    /// If `RuntimeConfiguration.emitsInitialStateOnSubscription` is true,
    /// current state is emitted immediately.
    public func stateStream(
        bufferingPolicy: AsyncStream<F.State>.Continuation.BufferingPolicy = .bufferingNewest(1)
    ) -> AsyncStream<F.State> {
        AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            let token = UUID()
            stateContinuations[token] = continuation

            if configuration.emitsInitialStateOnSubscription {
                continuation.yield(engine.state)
            }

            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removeStateContinuation(token)
                }
            }
        }
    }

    /// Subscribes to output events.
    public func outputStream(
        bufferingPolicy: AsyncStream<F.Output>.Continuation.BufferingPolicy = .bufferingNewest(50)
    ) -> AsyncStream<F.Output> {
        AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            let token = UUID()
            outputContinuations[token] = continuation
            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removeOutputContinuation(token)
                }
            }
        }
    }

    /// Sends an intent through reducer, commits state, and schedules resulting effects.
    public func send(_ intent: F.Intent) async {
        engine.send(intent, host: host)
        deliverEvents()
    }

    /// Cancels all managed tasks and finishes streams.
    public func shutdown() async {
        guard !engine.isShutDown else {
            return
        }

        engine.shutdown()
        await scope.shutdown()
        deliverEvents()
        finishStreams()
        engine.resumeIdleWaitersIfNeeded()
    }

    /// Suspends until there is no running/debouncing/queued effect left.
    public func waitUntilIdle() async {
        guard !engine.isShutDown, !engine.isIdle else {
            return
        }

        await withCheckedContinuation { continuation in
            engine.addIdleWaiter(continuation)
        }
    }

    private var host: FeatureEngine<F>.Host {
        FeatureEngine<F>.Host(isolation: self) { [weak self] in
            await self?.deliverEvents()
        }
    }

    private func removeStateContinuation(_ token: UUID) {
        stateContinuations[token] = nil
    }

    private func removeOutputContinuation(_ token: UUID) {
        outputContinuations[token] = nil
    }

    /// Publishes the engine's pending commits and outputs in commit order.
    private func deliverEvents() {
        for event in engine.takeEvents() {
            switch event {
            case .stateCommitted(let state):
                for continuation in stateContinuations.values {
                    continuation.yield(state)
                }
            case .outputsPublished(let outputs):
                for output in outputs {
                    for continuation in outputContinuations.values {
                        continuation.yield(output)
                    }
                }
            }
        }
    }

    private func finishStreams() {
        for continuation in stateContinuations.values {
            continuation.finish()
        }
        stateContinuations.removeAll(keepingCapacity: false)

        for continuation in outputContinuations.values {
            continuation.finish()
        }
        outputContinuations.removeAll(keepingCapacity: false)
    }
}
