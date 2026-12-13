import Foundation
import ConstruktKit

/// Deterministic, test-controlled time source for `FeatureRuntime`.
///
/// Sleeps started through `clock` never use wall-clock time: they finish only when the
/// test moves time forward with `advance(by:)`. Cancelling a sleeping task finishes its
/// sleep with `CancellationError` immediately.
///
/// ```swift
/// let manual = ManualRuntimeClock()
/// let runtime = FeatureRuntime<Search>(
///     dependencies: deps,
///     configuration: .init(clock: manual.clock),
///     effectExecutor: executor
/// )
/// await runtime.send(.query("a"))
/// await manual.waitForSleepers(count: 1)   // debounce timer is now armed
/// manual.advance(by: 0.3)                    // fires the debounced effect
/// await runtime.waitUntilIdle()
/// ```
///
/// Thread-safe: all state is guarded by a lock, so it can be shared across tasks.
public final class ManualRuntimeClock: @unchecked Sendable {
    private struct Sleeper {
        let deadline: TimeInterval
        let sequence: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct SleeperCountWaiter {
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var currentTime: TimeInterval
    private var nextSequence: UInt64 = 0
    private var sleepers: [UUID: Sleeper] = [:]
    private var cancelledSleeperIDs: Set<UUID> = []
    private var countWaiters: [SleeperCountWaiter] = []

    /// Creates a manual clock starting at `now` seconds.
    public init(now: TimeInterval = 0) {
        self.currentTime = now
    }

    /// `RuntimeClock` to inject via `RuntimeConfiguration(clock:)`.
    public var clock: RuntimeClock {
        RuntimeClock { [self] interval in
            try await self.sleep(interval)
        }
    }

    /// Current virtual time in seconds.
    public var now: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return currentTime
    }

    /// Number of sleeps currently suspended on this clock.
    public var pendingSleeperCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sleepers.count
    }

    /// Moves virtual time forward and resumes every sleep whose deadline has been reached,
    /// in deadline order (ties in start order).
    public func advance(by interval: TimeInterval) {
        lock.lock()
        currentTime += max(0, interval)
        let now = currentTime
        let due = sleepers
            .filter { $0.value.deadline <= now }
            .sorted { lhs, rhs in
                if lhs.value.deadline != rhs.value.deadline {
                    return lhs.value.deadline < rhs.value.deadline
                }
                return lhs.value.sequence < rhs.value.sequence
            }
        due.forEach { sleepers[$0.key] = nil }
        lock.unlock()

        due.forEach { $0.value.continuation.resume() }
    }

    /// Suspends until at least `count` sleeps are pending on this clock.
    ///
    /// Use it before `advance(by:)` so the runtime has actually armed its timer;
    /// otherwise a sleep that starts after `advance` is measured from the new time.
    /// This wait is not cancellable; only call it when the sleeps are expected.
    public func waitForSleepers(count: Int = 1) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if sleepers.count >= count {
                lock.unlock()
                continuation.resume()
                return
            }
            countWaiters.append(.init(count: count, continuation: continuation))
            lock.unlock()
        }
    }

    private func sleep(_ interval: TimeInterval) async throws {
        try Task.checkCancellation()

        let id = UUID()
        defer { forgetCancellation(id: id) }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                registerSleeper(id: id, interval: interval, continuation: continuation)
            }
        } onCancel: {
            cancelSleeper(id: id)
        }
    }

    private func registerSleeper(
        id: UUID,
        interval: TimeInterval,
        continuation: CheckedContinuation<Void, Error>
    ) {
        lock.lock()
        if cancelledSleeperIDs.remove(id) != nil {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }

        if interval <= 0 {
            lock.unlock()
            continuation.resume()
            return
        }

        nextSequence &+= 1
        sleepers[id] = Sleeper(
            deadline: currentTime + interval,
            sequence: nextSequence,
            continuation: continuation
        )

        let pendingCount = sleepers.count
        let ready = countWaiters.filter { $0.count <= pendingCount }
        countWaiters.removeAll { $0.count <= pendingCount }
        lock.unlock()

        ready.forEach { $0.continuation.resume() }
    }

    private func cancelSleeper(id: UUID) {
        lock.lock()
        guard let sleeper = sleepers.removeValue(forKey: id) else {
            cancelledSleeperIDs.insert(id)
            lock.unlock()
            return
        }
        lock.unlock()
        sleeper.continuation.resume(throwing: CancellationError())
    }

    private func forgetCancellation(id: UUID) {
        lock.lock()
        cancelledSleeperIDs.remove(id)
        lock.unlock()
    }
}

public extension RuntimeClock {
    /// Clock whose sleeps return immediately (after a cancellation check).
    ///
    /// Useful when a test does not care about delays at all.
    static var immediate: RuntimeClock {
        RuntimeClock { _ in
            try Task.checkCancellation()
            await Task.yield()
            try Task.checkCancellation()
        }
    }
}
