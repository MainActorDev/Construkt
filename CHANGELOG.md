# Changelog

All notable changes to Construkt are documented here. Versions follow [Semantic Versioning](https://semver.org).

## [2.1.0] - Unreleased (release candidate)

Additive release. Every existing public API keeps its signature and default behaviour.

### Added

- **Injectable runtime clock.** `RuntimeClock` (`sleep: @Sendable (TimeInterval) async throws -> Void`,
  `RuntimeClock.live`) and `RuntimeConfiguration.clock` (default `.live`), with a new
  `RuntimeConfiguration.init(journalCapacity:emitsInitialStateOnSubscription:clock:)`.
  `FeatureRuntime` uses the configured clock for `.debounce` delays.
- **`ConstruktSwiftUI` product (iOS 16+).** `FeatureObservableStore<F>`: a `@MainActor`
  `ObservableObject` built on `FeatureRuntime`, with `@Published state`, ordered `send(_:)`,
  `sendAndWait(_:)`, `sendAndWaitUntilIdle(_:)`, `waitUntilIdle()`, per-subscriber `outputs`
  `AsyncStream`, `shutdown()` and `runtime`. Usable from Swift 6 language mode on the main actor.
- **`ConstruktTesting` product.** `ManualRuntimeClock` (deterministic `RuntimeClock` driven by
  `advance(by:)`, plus `waitForSleepers(count:)`, `now`, `pendingSleeperCount`) and
  `RuntimeClock.immediate`.
- Tests for the clock, `.debounce`/`.restartable`/`.dropIfRunning` policies, stale strategies and
  `FeatureObservableStore`.

### Changed

- `Package.swift`: two new library products and targets. `ConstruktKit` is unchanged
  (swift-tools 5.9, iOS 14, Swift 5 language mode). The new targets enable the
  `StrictConcurrency` experimental feature.
- With more than one product, Xcode names the package test scheme `Construkt-Package`
  (it was `Construkt` before).
