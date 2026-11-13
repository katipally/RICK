import AppKit
import Testing
@testable import RComputer

@Suite struct AppReachTests {
    @Test func classifiesByPolicyAndWhatTheAppShows() {
        #expect(AppKind.classify(policy: .regular, hasWindow: false, hasStatusItem: false) == "")
        #expect(AppKind.classify(policy: .accessory, hasWindow: false, hasStatusItem: true) == AppKind.menubar)
        #expect(AppKind.classify(policy: .accessory, hasWindow: true, hasStatusItem: false) == AppKind.menubar)
        #expect(AppKind.classify(policy: .accessory, hasWindow: false, hasStatusItem: false) == nil)
        #expect(AppKind.classify(policy: .prohibited, hasWindow: false, hasStatusItem: true) == nil)
        #expect(AppKind.classify(policy: .prohibited, hasWindow: true, hasStatusItem: false) == AppKind.background)
    }

    @Test func readsFollowTheTargetWhileItRuns() {
        #expect(ComputerTarget.select(target: 5, isRunning: { _ in true }, fallback: 9) == 5)
        #expect(ComputerTarget.select(target: 5, isRunning: { _ in false }, fallback: 9) == 9)
        #expect(ComputerTarget.select(target: nil, isRunning: { _ in true }, fallback: 9) == 9)
        #expect(ComputerTarget.select(target: nil, isRunning: { _ in true }, fallback: nil) == nil)
    }
}
