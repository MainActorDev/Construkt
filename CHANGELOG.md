# Changelog

All notable changes to Construkt are documented here. Versions follow [Semantic Versioning](https://semver.org).

## [2.2.1] - 2026-12-13

Patch release. No public API changes.

### Fixed

- `waitUntilIdle()` (on `FeatureRuntime` and `FeatureObservableStore`, and therefore
  `sendAndWaitUntilIdle(_:)`) could return while an effect was still running. This happened when
  a `.restartable` effect or a pending `.debounce` timer was the only work left and a new
  submission for the same key replaced it: the wait ended at the moment the old work was
  cancelled, before the replacement started. It now returns only when no effect is running,
  queued or debouncing, including replacements and effects started by other effects' feedback.
- An effect kept its key while its own feedback (or the intent returned by `mapEffectError`) was
  applied. A follow-up effect on the same key started from that feedback was therefore dropped
  by `.dropIfRunning` (journal: `alreadyRunning`), and a `.restartable` follow-up cancelled the
  effect that had just finished. A finished effect now releases its key before its feedback is
  applied, so such follow-ups (for example authorize, then create) start normally. A second
  submission made while the first effect is still running is dropped or restarts it as before.
  `.queue` is unchanged: a same-key follow-up is queued behind the effects already waiting.

## [2.2.0] - 2026-12-13

Additive release. Every existing public API keeps its signature; `FeatureRuntime` and
`FeatureStore` behave as before.

### Added

- **Synchronous `FeatureObservableStore`.** The store now runs the feature loop itself on the
  main actor. `send(_:)` reduces synchronously: when it returns, `state` holds the new state
  and the reducer's outputs have been delivered. Effects are scheduled afterwards; their
  feedback is applied on the main actor in completion order. For every reduce, `state` is
  published before that reduce's outputs.
- `FeatureObservableStore.onOutput(_ handler: @escaping @MainActor (F.Output) -> Void) -> AnyCancellable`:
  synchronous output callback, called in the same main-actor turn as the reduce that
  produced the output. The `outputs` `AsyncStream` is unchanged.
- `FeatureObservableStore.epoch: UInt64` and
  `FeatureObservableStore.journalSnapshot() -> [RuntimeJournalEntry<F.Intent, F.Effect>]`.
- Policy conformance tests that run every `EffectPolicy`, both stale strategies,
  `mapEffectError`, idle waiting, shutdown and scope cancellation against both
  `FeatureRuntime` and `FeatureObservableStore`, plus store-specific ordering,
  re-entrancy and deallocation tests.

### Changed

- Effect scheduling (epochs, `.latest` generations, queues, running/debounce tokens,
  stale checks, error mapping, journal, idle tracking, cancellation) moved out of
  `FeatureRuntime` into one internal engine (`FeatureEngine`, `package` access) shared by
  `FeatureRuntime` and `FeatureObservableStore`. There is one implementation of the policies.
- `FeatureObservableStore.sendAndWait(_:)` returns without suspending, because the reduction
  is already synchronous.
- Deallocating a `FeatureObservableStore` cancels its running effects immediately.
- Engine tasks are tracked by the engine and cancelled directly. The `RuntimeScope` passed
  at init is still honoured: shutting it down (or a parent) cancels every task of that
  runtime or store, including tasks started later.

### Removed

- `FeatureObservableStore.runtime` is marked unavailable: the store no longer runs on a
  `FeatureRuntime`, so there is no runtime to return. Use `state`, `epoch` and
  `journalSnapshot()` on the store. (Introduced in 2.1.0 the same day; no known users.)

### Fixed

- A `.debounce` timer that fired while a newer submission for the same key was replacing it
  could still launch its (superseded) effect. The timer now only launches if it is still the
  live timer for its key.

## [2.1.0] - 2026-12-13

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
