import Foundation

/// The one implementation of the `FeatureSpec` loop: reduce, epoch/commit, journal, effect
/// scheduling (`EffectPolicy`), stale/superseded checks, `mapEffectError`, idle tracking and
/// task cancellation. Shared by `FeatureRuntime` (actor) and `FeatureObservableStore`
/// (main actor).
///
/// Isolation contract (not compiler-checked, because `ConstruktKit` builds in Swift 5 mode):
/// - The engine is not `Sendable`. It belongs to exactly one owner isolation (an actor, or the
///   main actor) and every call into it is made from that isolation.
/// - Effect and debounce tasks never touch engine state off that isolation: they re-enter the
///   engine only through methods that take `isolation: isolated any Actor`, which hops to the
///   owner before running. The owner passes its isolation in `Host`.
/// - The engine never calls back into the owner synchronously. Committed states and outputs are
///   appended to an ordered outbox; the owner drains it with `takeEvents()` after each `send`
///   and whenever `Host.deliver` runs (after effect feedback). Draining in FIFO order keeps
///   state and outputs in reduce order.
package final class FeatureEngine<F: FeatureSpec> {
    /// How the engine reaches its owner from effect tasks.
    package struct Host: Sendable {
        /// The owner's isolation. Effect tasks hop here before touching the engine.
        package let isolation: any Actor

        /// Called on the owner's isolation after effect feedback was applied, so the owner can
        /// drain `takeEvents()`.
        package let deliver: @Sendable () async -> Void

        package init(isolation: any Actor, deliver: @escaping @Sendable () async -> Void) {
            self.isolation = isolation
            self.deliver = deliver
        }
    }

    /// Ordered outbox entry for the owner.
    package enum Event {
        case stateCommitted(F.State)
        case outputsPublished([F.Output])
    }

    /// Effect payload with the bookkeeping needed when its feedback arrives.
    private struct ScheduledEffect {
        let effect: F.Effect
        let originEpoch: UInt64
        let latestGeneration: UInt64?
    }

    /// Task classification used for cleanup and keyed bookkeeping.
    private enum TaskKind {
        case effect(key: EffectKey?, policy: EffectPolicy)
        case debounce(key: EffectKey)
    }

    /// Cancellation handle for every task the engine started. `Sendable`, so owners can cancel
    /// from a nonisolated `deinit`.
    package let tasks = FeatureEngineTasks()

    package private(set) var state: F.State
    package private(set) var epoch: UInt64 = 0
    package private(set) var isShutDown = false

    private let dependencies: F.Dependencies
    private let effectExecutor: FeatureEffectExecutor<F>
    private let clock: RuntimeClock
    private let scope: RuntimeScope
    private let scopeToken = UUID()
    private let scopeRegistration: Task<Void, Never>

    private var journal: RuntimeJournal<F.Intent, F.Effect>
    private var events: [Event] = []

    private var latestGenerationByKey: [EffectKey: UInt64] = [:]
    private var runningEffectTokenByKey: [EffectKey: UUID] = [:]
    private var debounceTokenByKey: [EffectKey: UUID] = [:]
    private var queuedEffectsByKey: [EffectKey: [ScheduledEffect]] = [:]
    private var taskKindsByToken: [UUID: TaskKind] = [:]
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    /// Creates an engine. When `scope` shuts down (directly or through a parent), every task the
    /// engine started or starts later is cancelled.
    package init(
        initialState: F.State,
        dependencies: F.Dependencies,
        scope: RuntimeScope,
        configuration: RuntimeConfiguration,
        effectExecutor: @escaping FeatureEffectExecutor<F>
    ) {
        self.state = initialState
        self.dependencies = dependencies
        self.effectExecutor = effectExecutor
        self.clock = configuration.clock
        self.scope = scope
        self.journal = RuntimeJournal(capacity: configuration.journalCapacity)

        let tasks = self.tasks
        let token = scopeToken
        self.scopeRegistration = Task {
            await scope.register(token: token) {
                tasks.cancelAll()
            }
        }
    }

    deinit {
        let scope = self.scope
        let token = scopeToken
        let registration = scopeRegistration
        Task {
            await registration.value
            await scope.unregister(token: token)
        }
    }

    /// True when no effect is running, debouncing or queued.
    package var isIdle: Bool {
        let hasQueuedEffects = queuedEffectsByKey.values.contains { !$0.isEmpty }
        return taskKindsByToken.isEmpty && !hasQueuedEffects
    }

    /// Bounded copy of the journal.
    package func journalSnapshot() -> [RuntimeJournalEntry<F.Intent, F.Effect>] {
        journal.snapshot()
    }

    /// Removes and returns pending outbox events in commit order.
    package func takeEvents() -> [Event] {
        guard !events.isEmpty else {
            return []
        }
        let pending = events
        events.removeAll()
        return pending
    }

    /// Reduces an intent synchronously, commits the new state (new epoch), records outputs in the
    /// outbox, then schedules the resulting effects. No-op after `shutdown()`.
    package func send(_ intent: F.Intent, host: Host) {
        guard !isShutDown else {
            return
        }

        journal.append(.intentReceived(intent))

        var nextState = state
        let reduced = F.reduce(state: &nextState, intent: intent)

        epoch &+= 1
        state = nextState
        journal.append(.stateCommitted(epoch: epoch))
        events.append(.stateCommitted(nextState))
        recordOutputs(reduced.outputs)

        for effect in reduced.effects {
            schedule(effect: effect, originEpoch: epoch, host: host)
        }

        resumeIdleWaitersIfNeeded()
    }

    /// Stops accepting intents and cancels every task. Idle waiters are resumed by
    /// `resumeIdleWaitersIfNeeded()`, which the owner calls when its own teardown is done.
    package func shutdown() {
        guard !isShutDown else {
            return
        }
        isShutDown = true
        tasks.cancelAll()
    }

    /// Registers a waiter that resumes once the engine is idle or shut down.
    package func addIdleWaiter(_ continuation: CheckedContinuation<Void, Never>) {
        if isShutDown || isIdle {
            continuation.resume()
            return
        }
        idleWaiters.append(continuation)
    }

    /// Resumes idle waiters when the engine is idle or shut down.
    ///
    /// Only call this where engine bookkeeping is consistent: at the end of `send` (after every
    /// effect it scheduled is registered), at the end of `completeTask` (after a queue lane
    /// started its next effect), and from the owner after shutdown. Never call it between
    /// removing a task and registering its replacement (restartable, debounce): a waiter
    /// resumed there would return while the replacement runs.
    package func resumeIdleWaitersIfNeeded() {
        guard isShutDown || isIdle else {
            return
        }

        guard !idleWaiters.isEmpty else {
            return
        }

        let waiters = idleWaiters
        idleWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }

    private func recordOutputs(_ outputs: [F.Output]) {
        guard !outputs.isEmpty else {
            return
        }

        journal.append(.outputPublished(count: outputs.count))
        events.append(.outputsPublished(outputs))
    }

    /// Schedules an effect according to its policy.
    private func schedule(effect: F.Effect, originEpoch: UInt64, host: Host) {
        let policy = F.policy(for: effect)
        journal.append(.effectScheduled(effect, policy: policy, epoch: originEpoch))
        let scheduled = ScheduledEffect(effect: effect, originEpoch: originEpoch, latestGeneration: nil)

        switch policy {
        case .concurrent:
            launchEffect(scheduled, policy: policy, host: host)

        case .latest(let key):
            // Every submission increments the generation; only the newest generation's
            // feedback is accepted on completion.
            let generation = (latestGenerationByKey[key] ?? 0) &+ 1
            latestGenerationByKey[key] = generation
            let latest = ScheduledEffect(effect: effect, originEpoch: originEpoch, latestGeneration: generation)
            launchEffect(latest, policy: policy, host: host)

        case .queue(let key):
            queuedEffectsByKey[key, default: []].append(scheduled)

            if runningEffectTokenByKey[key] == nil {
                startNextQueuedEffect(for: key, host: host)
            }

        case .dropIfRunning(let key):
            if runningEffectTokenByKey[key] != nil {
                journal.append(.effectDropped(effect, reason: .alreadyRunning))
                return
            }

            launchEffect(scheduled, policy: policy, host: host)

        case .restartable(let key):
            if let token = runningEffectTokenByKey[key] {
                cancelManagedTask(token)
            }

            launchEffect(scheduled, policy: policy, host: host)

        case .debounce(let key, let delay):
            if let token = debounceTokenByKey[key] {
                cancelManagedTask(token)
            }

            launchDebounceTimer(scheduled, key: key, delay: delay, host: host)
        }
    }

    /// Starts the next queued effect for `key` when its lane is free.
    private func startNextQueuedEffect(for key: EffectKey, host: Host) {
        guard runningEffectTokenByKey[key] == nil else {
            return
        }

        guard var queue = queuedEffectsByKey[key], !queue.isEmpty else {
            queuedEffectsByKey[key] = nil
            return
        }

        let next = queue.removeFirst()
        queuedEffectsByKey[key] = queue.isEmpty ? nil : queue
        launchEffect(next, policy: .queue(key), host: host)
    }

    /// Starts a timer task; when it fires (and is still the live timer for `key`), the effect is
    /// launched on the owner's isolation.
    private func launchDebounceTimer(_ scheduled: ScheduledEffect, key: EffectKey, delay: TimeInterval, host: Host) {
        let token = UUID()
        let clock = self.clock
        let normalizedDelay = max(0, delay)
        let owner = host.isolation
        let deliver = host.deliver

        taskKindsByToken[token] = .debounce(key: key)
        debounceTokenByKey[key] = token

        let task = Task { [weak self, weak owner] in
            var fired = true
            do {
                try await clock.sleep(normalizedDelay)
            } catch {
                fired = false
            }

            guard let self, let owner else {
                return
            }

            await self.finishDebounceTimer(
                .init(token: token, key: key, delay: normalizedDelay, scheduled: scheduled, fired: fired),
                deliver: deliver,
                isolation: owner
            )
        }
        tasks.insert(task, for: token)
    }

    private struct DebounceTimer {
        let token: UUID
        let key: EffectKey
        let delay: TimeInterval
        let scheduled: ScheduledEffect
        let fired: Bool
    }

    private func finishDebounceTimer(
        _ timer: DebounceTimer,
        deliver: @escaping @Sendable () async -> Void,
        isolation owner: isolated any Actor
    ) {
        // A timer replaced or cancelled while hopping back must not launch its effect.
        if timer.fired, taskKindsByToken[timer.token] != nil {
            if debounceTokenByKey[timer.key] == timer.token {
                debounceTokenByKey[timer.key] = nil
            }
            launchEffect(
                timer.scheduled,
                policy: .debounce(timer.key, timer.delay),
                host: Host(isolation: owner, deliver: deliver)
            )
        }

        completeTask(timer.token, host: Host(isolation: owner, deliver: deliver))
    }

    private func launchEffect(_ scheduled: ScheduledEffect, policy: EffectPolicy, host: Host) {
        let token = UUID()
        let owner = host.isolation
        let deliver = host.deliver

        if let key = policy.key {
            runningEffectTokenByKey[key] = token
        }
        taskKindsByToken[token] = .effect(key: policy.key, policy: policy)

        let task = Task { [weak self, weak owner] in
            guard let self, let owner else {
                return
            }

            await self.runEffect(
                RunningEffect(scheduled: scheduled, token: token, policy: policy),
                deliver: deliver,
                isolation: owner
            )
        }
        tasks.insert(task, for: token)
    }

    private struct RunningEffect {
        let scheduled: ScheduledEffect
        let token: UUID
        let policy: EffectPolicy
    }

    /// Runs on the owner's isolation; only the executor call itself leaves it.
    private func runEffect(
        _ running: RunningEffect,
        deliver: @escaping @Sendable () async -> Void,
        isolation owner: isolated any Actor
    ) async {
        let effect = running.scheduled.effect
        let originEpoch = running.scheduled.originEpoch
        journal.append(.effectStarted(effect, epoch: originEpoch))

        do {
            let feedback = try await effectExecutor(effect, dependencies)

            if Task.isCancelled {
                journal.append(.effectCancelled(effect))
                completeTask(running.token, host: Host(isolation: owner, deliver: deliver))
                return
            }

            if let reason = dropReason(for: running) {
                journal.append(.effectDropped(effect, reason: reason))
                completeTask(running.token, host: Host(isolation: owner, deliver: deliver))
                return
            }

            let host = Host(isolation: owner, deliver: deliver)
            releaseKeyBeforeFeedback(running)
            recordOutputs(feedback.outputs)
            for intent in feedback.intents {
                send(intent, host: host)
            }

            journal.append(.effectCompleted(effect, epoch: originEpoch))
        } catch is CancellationError {
            journal.append(.effectCancelled(effect))
        } catch {
            journal.append(.effectFailed(effect, message: String(describing: error)))
            releaseKeyBeforeFeedback(running)

            if let mappedIntent = F.mapEffectError(error, effect: effect) {
                send(mappedIntent, host: Host(isolation: owner, deliver: deliver))
            }
        }

        await deliver()
        completeTask(running.token, host: Host(isolation: owner, deliver: deliver))
    }

    /// Stale (`staleStrategy == .drop` and epoch moved) or superseded (`.latest`) feedback.
    private func dropReason(for running: RunningEffect) -> PolicyDropReason? {
        let scheduled = running.scheduled

        if F.staleStrategy(for: scheduled.effect) == .drop, scheduled.originEpoch != epoch {
            return .staleEpoch
        }

        if case .latest(let key) = running.policy,
           let generation = scheduled.latestGeneration,
           latestGenerationByKey[key] != generation {
            return .supersededByLatest
        }

        return nil
    }

    /// A finished effect no longer occupies its key while its feedback (or mapped error intent)
    /// is applied, so a follow-up effect on the same key that the feedback schedules launches
    /// normally: `.dropIfRunning` does not drop it and `.restartable` does not cancel the
    /// finishing effect. The task stays registered in `taskKindsByToken` until `completeTask`,
    /// so idle tracking still covers the feedback.
    ///
    /// `.queue` keeps its key until `completeTask`: a same-key follow-up is appended to the lane
    /// and starts after the effects already queued, in order.
    private func releaseKeyBeforeFeedback(_ running: RunningEffect) {
        if case .queue(_) = running.policy {
            return
        }

        guard let key = running.policy.key, runningEffectTokenByKey[key] == running.token else {
            return
        }

        runningEffectTokenByKey[key] = nil
    }

    /// Cancels a task and forgets its bookkeeping. Does not resume idle waiters: callers run
    /// inside `send`, which registers the replacement task first and resumes waiters at its end.
    private func cancelManagedTask(_ token: UUID) {
        tasks.cancel(token)

        if let kind = taskKindsByToken[token] {
            switch kind {
            case .effect(let key, _):
                if let key, runningEffectTokenByKey[key] == token {
                    runningEffectTokenByKey[key] = nil
                }
            case .debounce(let key):
                if debounceTokenByKey[key] == token {
                    debounceTokenByKey[key] = nil
                }
            }
        }

        taskKindsByToken[token] = nil
    }

    private func completeTask(_ token: UUID, host: Host) {
        tasks.remove(token)

        guard let kind = taskKindsByToken.removeValue(forKey: token) else {
            return
        }

        switch kind {
        case .effect(let key, let policy):
            if let key, runningEffectTokenByKey[key] == token {
                runningEffectTokenByKey[key] = nil
            }

            if case .queue(let key) = policy {
                startNextQueuedEffect(for: key, host: host)
            }

        case .debounce(let key):
            if debounceTokenByKey[key] == token {
                debounceTokenByKey[key] = nil
            }
        }

        resumeIdleWaitersIfNeeded()
    }
}

/// Lock-protected registry of an engine's running tasks.
///
/// Once `cancelAll()` ran (engine shutdown, owner deinit, or `RuntimeScope` shutdown), the
/// registry is closed and every task inserted later is cancelled immediately.
package final class FeatureEngineTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var isClosed = false

    package init() {}

    package var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tasks.isEmpty
    }

    package func insert(_ task: Task<Void, Never>, for token: UUID) {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            task.cancel()
            return
        }
        tasks[token] = task
        lock.unlock()
    }

    package func remove(_ token: UUID) {
        lock.lock()
        tasks[token] = nil
        lock.unlock()
    }

    package func cancel(_ token: UUID) {
        lock.lock()
        let task = tasks.removeValue(forKey: token)
        lock.unlock()
        task?.cancel()
    }

    package func cancelAll() {
        lock.lock()
        isClosed = true
        let all = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        all.forEach { $0.cancel() }
    }
}
