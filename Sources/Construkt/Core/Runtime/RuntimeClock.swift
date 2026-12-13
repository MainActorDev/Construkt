import Foundation

/// Sleep abstraction used by `FeatureRuntime` whenever it has to wait for time to pass
/// (for example `.debounce` delays).
///
/// The runtime uses `RuntimeConfiguration.clock`, which defaults to `.live`.
/// Tests can inject a controllable clock (see `ManualRuntimeClock` in `ConstruktTesting`)
/// to make time-based policies deterministic.
///
/// Contract for custom clocks:
/// - `sleep` receives a non-negative interval in seconds.
/// - `sleep` must throw `CancellationError` (or any error) when the calling task is
///   cancelled; the runtime treats a throwing sleep as a cancelled wait.
public struct RuntimeClock: Sendable {
    /// Suspends the calling task for the given interval (seconds).
    public var sleep: @Sendable (TimeInterval) async throws -> Void

    public init(sleep: @escaping @Sendable (TimeInterval) async throws -> Void) {
        self.sleep = sleep
    }

    /// Wall-clock implementation: `ContinuousClock` on iOS 16+, `Task.sleep(nanoseconds:)` before.
    public static let live = RuntimeClock { delay in
        let normalizedDelay = max(0, delay)

        if #available(iOS 16.0, macOS 13.0, *) {
            let clock = ContinuousClock()
            try await clock.sleep(for: .seconds(normalizedDelay))
            return
        }

        let upperBound = TimeInterval(UInt64.max) / 1_000_000_000
        let clampedDelay = min(normalizedDelay, upperBound)
        let nanoseconds = UInt64(clampedDelay * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}
