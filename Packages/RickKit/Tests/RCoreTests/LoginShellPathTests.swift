#if os(macOS)
import Foundation
import Testing
@testable import RCore

@Suite struct LoginShellPathTests {
    @Test func mergeKeepsLoginFirstDropsRepeatsAndKeepsKnownDirs() {
        let dirs = LoginShellPath.merged(login: ["/a", "/b"], current: "/b:/c::/usr/bin", home: "/h")
        #expect(Array(dirs.prefix(4)) == ["/a", "/b", "/c", "/usr/bin"])
        #expect(dirs.count == Set(dirs).count)
        #expect(["/h/.asdf/shims", "/h/.local/share/mise/shims", "/opt/homebrew/bin"].allSatisfy(dirs.contains))
    }

    @Test func aShellPrintsItsPathBetweenMarkersEvenWithNoiseAround() throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("rick-shell-\(UUID().uuidString)")
        try "#!/bin/sh\necho noise\nprintf '<<rick-path>>/x/bin:/y/bin<<rick-path>>'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }
        #expect(LoginShellPath.discover(shell: script.path) == ["/x/bin", "/y/bin"])
    }

    @Test func aMissingOrSlowShellFallsBackToNothing() throws {
        #expect(LoginShellPath.discover(shell: "/nonexistent/shell").isEmpty)
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("rick-slow-\(UUID().uuidString)")
        try "#!/bin/sh\nsleep 5\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }
        #expect(LoginShellPath.discover(shell: script.path, timeout: .milliseconds(200)).isEmpty)
    }
}
#endif
