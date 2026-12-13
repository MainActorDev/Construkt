import Combine
import Foundation
import Testing
import ConstruktKit
import ConstruktSwiftUI
import ConstruktTesting

/// Main-actor tests for the SwiftUI-facing `FeatureObservableStore`.
@Suite("FeatureObservableStore", .serialized)
@MainActor
struct FeatureObservableStoreTests {

    @available(iOS 16.0, macOS 13.0, *)
    @Test("Publishes every committed state in order on the main actor")
    func publishesStateInOrder() async {
        let store = makeStore()
        var published: [Int] = []
        let cancellable = store.$state.sink { state in
            #expect(Thread.isMainThread)
            published.append(state.counter)
        }

        for _ in 0..<5 {
            store.send(.increment)
        }
        await store.sendAndWaitUntilIdle(.increment)

        cancellable.cancel()
        #expect(published == [0, 1, 2, 3, 4, 5, 6])
        #expect(store.state.counter == 6)
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("Fire-and-forget sends keep call order with awaited sends")
    func sendOrderingIsStable() async {
        let store = makeStore()

        store.send(.append("a"))
        store.send(.append("b"))
        await store.sendAndWaitUntilIdle(.append("c"))

        #expect(store.state.log == ["a", "b", "c"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("sendAndWaitUntilIdle returns with effect feedback applied")
    func sendAndWaitUntilIdleSettlesEffects() async {
        let store = makeStore()

        await store.sendAndWaitUntilIdle(.load(42))

        #expect(store.state.loaded == 42)
        #expect(store.state.log == ["load:42"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("Outputs are delivered in order to every subscriber")
    func outputsAreDelivered() async {
        let store = makeStore()
        var first = store.outputs.makeAsyncIterator()
        var second = store.outputs.makeAsyncIterator()

        store.send(.emit("x"))
        await store.sendAndWaitUntilIdle(.load(1))

        #expect(await first.next() == .message("x"))
        #expect(await first.next() == .message("loaded:1"))
        #expect(await second.next() == .message("x"))
        #expect(await second.next() == .message("loaded:1"))
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("Manual clock drives debounce through the observable store")
    func manualClockDebounceThroughStore() async {
        let manual = ManualRuntimeClock()
        let store = makeStore(configuration: RuntimeConfiguration(clock: manual.clock))

        await store.sendAndWait(.search("a"))
        await store.sendAndWait(.search("ab"))
        await manual.waitForSleepers(count: 1)
        #expect(store.state.log.isEmpty)

        manual.advance(by: 0.3)
        await store.waitUntilIdle()

        #expect(store.state.log == ["search:ab"])
    }

    @available(iOS 16.0, macOS 13.0, *)
    @Test("Initial state override is published and shutdown stops processing")
    func initialStateOverrideAndShutdown() async {
        var initial = ObservableTestFeature.initialState
        initial.counter = 10
        let store = makeStore(initialState: initial)
        var outputs = store.outputs.makeAsyncIterator()

        #expect(store.state.counter == 10)
        await store.sendAndWaitUntilIdle(.increment)
        #expect(store.state.counter == 11)

        await store.shutdown()
        store.send(.increment)
        await store.sendAndWaitUntilIdle(.increment)

        #expect(store.state.counter == 11)
        #expect(await outputs.next() == nil)
    }

    @available(iOS 16.0, macOS 13.0, *)
    private func makeStore(
        initialState: ObservableTestFeature.State = ObservableTestFeature.initialState,
        configuration: RuntimeConfiguration = .init()
    ) -> FeatureObservableStore<ObservableTestFeature> {
        FeatureObservableStore(
            initialState: initialState,
            dependencies: .init(),
            configuration: configuration
        ) { effect, _ in
            switch effect {
            case .load(let value):
                await Task.yield()
                return .init(intents: [.applyLoad(value)], outputs: [.message("loaded:\(value)")])
            case .search(let query):
                return .init(intents: [.append("search:\(query)")])
            }
        }
    }
}

private struct ObservableTestFeature: FeatureSpec {
    struct State: Equatable, Sendable {
        var counter = 0
        var log: [String] = []
        var loaded: Int?
    }

    enum Intent: Sendable {
        case increment
        case append(String)
        case emit(String)
        case load(Int)
        case applyLoad(Int)
        case search(String)
    }

    enum Effect: Hashable, Sendable {
        case load(Int)
        case search(String)
    }

    enum Output: Equatable, Sendable {
        case message(String)
    }

    struct Dependencies: Sendable {}

    static var initialState: State {
        .init()
    }

    static func reduce(state: inout State, intent: Intent) -> ReduceResult<Effect, Output> {
        switch intent {
        case .increment:
            state.counter += 1
            return .none
        case .append(let value):
            state.log.append(value)
            return .none
        case .emit(let value):
            return .init(outputs: [.message(value)])
        case .load(let value):
            return .init(effects: [.load(value)])
        case .applyLoad(let value):
            state.loaded = value
            state.log.append("load:\(value)")
            return .none
        case .search(let query):
            return .init(effects: [.search(query)])
        }
    }

    static func policy(for effect: Effect) -> EffectPolicy {
        switch effect {
        case .load:
            return .concurrent
        case .search:
            return .debounce("search", 0.3)
        }
    }
}
