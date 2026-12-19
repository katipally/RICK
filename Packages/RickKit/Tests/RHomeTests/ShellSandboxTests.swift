import Testing
@testable import RHome

private func profile(_ mode: ShellSandboxMode, directory: String = "/Users/me/work", grants: [String] = ["/Users/me/Rick"], hidden: [String] = ["/Users/me/.ssh"]) -> String {
    ShellSandbox.profile(mode, directory: directory, grants: grants, hidden: hidden, home: "/Users/me", temporary: ["/private/tmp"])
}

@Test func standardWritesToTheWorkFolderGrantsTempAndCachesAndOpensTheNetwork() {
    let text = profile(.standard)
    for path in ["/Users/me/work", "/Users/me/Rick", "/private/tmp", "/Users/me/.npm", "/Users/me/Library/Caches"] { #expect(text.contains("(subpath \"\(path)\")"), "\(path)") }
    #expect(text.contains("(allow network*)\n") && text.contains("(allow file-read*)"))
    #expect(!text.contains("(subpath \"/Users/me\")"))
}

@Test func strictWritesOnlyToTheWorkFolderAndTempAndReachesOnlyThisMac() {
    let text = profile(.strict)
    #expect(text.contains("(subpath \"/Users/me/work\")") && text.contains("(subpath \"/private/tmp\")"))
    for path in ["/Users/me/Rick", "/Users/me/.npm"] { #expect(!text.contains("(subpath \"\(path)\")"), "\(path)") }
    #expect(!text.contains("(allow network*)\n") && text.contains(#"(remote ip "localhost:*")"#))
}

@Test func secretsAreDeniedLastSoNoOpenFolderUncoversThem() throws {
    let text = profile(.standard, directory: "/Users/me/.ssh")
    let deny = try #require(text.range(of: "(deny file-read* file-write* (subpath \"/Users/me/.ssh\"))"))
    #expect(text.range(of: "(allow file-write*")!.lowerBound < deny.lowerBound && text.hasSuffix("(subpath \"/Users/me/.ssh\"))"))
}

@Test func keychainDaemonsAndScriptableAppsAreClosedInBothModesButTrustAndNormalAppsStayOpen() throws {
    for mode in [ShellSandboxMode.standard, .strict] {
        let text = profile(mode)
        #expect(text.contains(#"(deny mach-lookup (global-name "com.apple.SecurityServer" "#), "\(mode)")
        #expect(!text.contains("com.apple.trustd"))
        for app in ["com.apple.Terminal", "com.googlecode.iterm2", "com.apple.systemevents", "com.apple.finder", "com.apple.Automator", "com.apple.shortcuts"] {
            #expect(text.contains("\"\(app)\""), "\(app)")
        }
        #expect(text.contains(#"(deny process-exec (literal "/usr/bin/shortcuts"))"#), "\(mode)")
        #expect(!text.contains("com.apple.Notes") && !text.contains("com.apple.mail"))
        let allow = try #require(text.range(of: "(allow mach-lookup)"))
        #expect(allow.lowerBound < text.range(of: "(deny mach-lookup")!.lowerBound)
    }
}

@Test func toolBinFoldersInsideTheWritableCachesStayReadOnlyAfterTheCachesOpen() throws {
    let text = profile(.standard, grants: ["/Users/me/Rick", "/Users/me/.local"])
    let deny = try #require(text.range(of: "(deny file-write* (subpath \"/Users/me/.cargo/bin\")"))
    #expect(text.range(of: "(allow file-write*")!.lowerBound < deny.lowerBound)
    for path in ["/Users/me/go/bin", "/Users/me/.bun/bin", "/Users/me/.npm-global/bin", "/Users/me/.local/bin"] { #expect(text[deny.lowerBound...].contains("(subpath \"\(path)\")"), "\(path)") }
    #expect(text.contains("(subpath \"/Users/me/.cargo\")"))
}

@Test func homeAndAboveAreNeverOpenedAsAWholeWhetherWorkFolderOrGrant() {
    for directory in ["/Users/me", "/Users", "/"] {
        let text = profile(.standard, directory: directory, grants: ["/Users/me", "/Users", "/"])
        for path in ["/Users/me", "/Users", "/"] { #expect(!text.contains("(subpath \"\(path)\")"), "\(directory) \(path)") }
    }
}

@Test func pathsAreEscapedSoANameCannotEndTheStringEarly() {
    let text = profile(.standard, directory: "/Users/me/a\") (allow file-write* (subpath \"/\")) (\"\n\\")
    #expect(text.contains(#"(subpath "/Users/me/a\") (allow file-write* (subpath \"/\")) (\"\n\\")"#))
    #expect(!text.contains("\n\\"))
}

@Test func offIsAnOpenProfileAndNothingIsHiddenFromItsReader() {
    #expect(profile(.off) == "(version 1)\n(allow default)")
}

@Test func aFailureThatReadsLikeTheSandboxIsOfferedOutsideAndOneThatDoesNotIsLeftAlone() {
    #expect(ShellSandbox.blocked("touch: /x: Operation not permitted", status: 1, mode: .standard))
    #expect(ShellSandbox.blocked("sandbox-exec: sandbox_apply: Operation not permitted", status: 71, mode: .standard))
    #expect(!ShellSandbox.blocked("Operation not permitted", status: 0, mode: .standard), "a command that succeeded needs nothing")
    #expect(!ShellSandbox.blocked("Operation not permitted", status: 1, mode: .off))
    #expect(!ShellSandbox.blocked("cat: nope: No such file or directory", status: 1, mode: .standard))
    #expect(ShellSandbox.blocked("curl: (6) Could not resolve host: example.com", status: 6, mode: .strict))
    #expect(!ShellSandbox.blocked("curl: (6) Could not resolve host: example.com", status: 6, mode: .standard), "a lookup fails for other reasons when the network is open")
}
