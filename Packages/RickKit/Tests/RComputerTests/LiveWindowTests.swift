import Foundation
import Testing
@testable import RChat
@testable import RComputer

@Suite struct LiveWindowTests {
    @Test func aLookWaitsForNothingWhileTheDriverIsBusyWithAModelCall() async throws {
        let host = DriverHost(backend: FakeBackend(hold: true))
        let running = Task { try? await host.call(name: "click", arguments: .object([:])) }
        defer { running.cancel() }
        for _ in 0..<200 where !(await host.isBusy) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await host.isBusy)
        let shot = try await LiveWindow.shot(of: TaskControl.Target(windowID: 1, pid: 1), host: host)
        #expect(shot == nil, "the view keeps its last still")
    }
}
