import Foundation
import os
import Testing
@testable import RChat
@testable import RModels

private func activation() -> ModelRuntime.Activation {
    ModelRuntime.Activation(choice: ModelChoice(spec: ModelCatalog.apple, requested: ModelCatalog.apple, problem: nil), backend: localBackend())
}

@Test func nothingLoadsUntilTheFirstAskAndEveryAskGetsTheSameLoad() async {
    let count = OSAllocatedUnfairLock(initialState: 0)
    let lazy = LazyActivation { count.withLock { $0 += 1 }; try? await Task.sleep(for: .milliseconds(30)); return activation() }
    let before = await lazy.wasUsed()
    #expect(!before && count.withLock { $0 } == 0)
    async let first = lazy.get(), second = lazy.get()
    _ = await (first, second)
    let after = await lazy.wasUsed()
    #expect(count.withLock { $0 } == 1 && after)
}
