import Foundation
import os
import Testing
@testable import RChat
@testable import RTools

private func folder() -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "rick-download-\(UUID().uuidString)").resolvingSymlinksInPath()
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let bucket = "https://storage.googleapis.com/chrome-for-testing-public/"

/// Google's two lists, a zip holding a program that exits at once, and counts of what was asked for.
private final class FakeGoogle: Sendable {
    let work = folder(), platform = "mac-test"
    let downloads = OSAllocatedUnfairLock(initialState: 0)
    var zip: URL { work.appending(path: "fixture.zip") }

    init() throws {
        let app = work.appending(path: "payload/chrome-\(platform)/\(ChromeForTesting.appName).app/Contents/MacOS")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let program = app.appending(path: ChromeForTesting.appName)
        try Data("#!/bin/sh\nexec sleep 600\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let made = Process()
        made.executableURL = URL(filePath: "/usr/bin/ditto")
        made.arguments = ["-c", "-k", "--keepParent", work.appending(path: "payload/chrome-\(platform)").path, zip.path]
        try made.run(); made.waitUntilExit()
    }

    func tool(url: String? = nil, md5: String? = nil, size: String = "1000") throws -> ChromeForTesting {
        let zipURL = url ?? bucket + "9.9.9.9/\(platform)/chrome-\(platform).zip"
        let sum = try md5 ?? ChromeForTesting.md5(of: zip)
        let index = #"{"channels":{"Beta":{"version":"0.0.0.0","downloads":{}},"Stable":{"version":"9.9.9.9","downloads":{"chrome":[{"platform":"mac-other","url":"\#(bucket)x"},{"platform":"\#(platform)","url":"\#(zipURL)"}]}}}}"#
        var tool = ChromeForTesting()
        tool.platform = platform
        tool.get = { address in
            if address.host == "googlechromelabs.github.io" { return Data(index.utf8) }
            guard address.absoluteString.hasSuffix("9.9.9.9%2F\(self.platform)%2Fchrome-\(self.platform).zip") else { throw URLError(.fileDoesNotExist) }
            return Data(#"{"size":"\#(size)","md5Hash":"\#(sum)"}"#.utf8)
        }
        tool.download = { _, destination in
            self.downloads.withLock { $0 += 1 }
            try FileManager.default.copyItem(at: self.zip, to: destination)
        }
        return tool
    }
}

struct BrowserDownloadTests {
    @Test func latestPicksTheStableBuildForThisMacWithGooglesChecksum() async throws {
        let google = try FakeGoogle()
        defer { try? FileManager.default.removeItem(at: google.work) }
        let release = try await google.tool(size: "195027080").latest()
        #expect(release.version == "9.9.9.9" && release.size == 195_027_080 && release.url.absoluteString.hasSuffix("/chrome-mac-test.zip"))
        #expect(release.md5 == (try ChromeForTesting.md5(of: google.zip)))
        #expect(ChromeForTesting.card(release).contains("9.9.9.9") && ChromeForTesting.card(release).contains("Nothing is downloaded until you allow this"))
    }

    @Test func aFileOutsideGoogleStorageOrWithoutAChecksumIsNotFetched() async throws {
        let google = try FakeGoogle()
        defer { try? FileManager.default.removeItem(at: google.work) }
        await #expect(throws: ChatError.self) { try await google.tool(url: "https://evil.test/chrome.zip").latest() }
        await #expect(throws: ChatError.self) { try await google.tool(md5: "").latest() }
        await #expect(throws: ChatError.self) { try await google.tool(size: "0").latest() }
    }

    @Test func declinedMeansNothingIsDownloadedOrWritten() async throws {
        let google = try FakeGoogle(), target = google.work.appending(path: "browser")
        defer { try? FileManager.default.removeItem(at: google.work) }
        await #expect(throws: ChatError.self) { try await google.tool().install(into: target) { _ in throw ChatError.declined("no") } }
        #expect(google.downloads.withLock { $0 } == 0 && !FileManager.default.fileExists(atPath: target.path))
    }

    @Test func aCheckedDownloadIsUnpackedIntoRicksFolderAndFoundAgainWithoutAsking() async throws {
        let google = try FakeGoogle(), target = google.work.appending(path: "browser")
        defer { try? FileManager.default.removeItem(at: google.work) }
        let shown = OSAllocatedUnfairLock(initialState: [String]())
        let install = try await google.tool().install(into: target) { card in shown.withLock { $0.append(card) } }
        #expect(shown.withLock { $0.count } == 1 && install.name == "Chrome for Testing" && install.support.isEmpty)
        #expect(install.executable.path.hasPrefix(target.appending(path: "chromium").path) && FileManager.default.isExecutableFile(atPath: install.executable.path))
        #expect(BrowserLocator.downloaded(in: target) == install)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == ["chromium"], "no staging is left behind")
        #expect(((try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]) as? Int) == 0o700)
    }

    @Test func aDownloadThatDoesNotMatchTheChecksumIsDeletedAndNothingIsInstalled() async throws {
        let google = try FakeGoogle(), target = google.work.appending(path: "browser")
        defer { try? FileManager.default.removeItem(at: google.work) }
        await #expect(throws: ChatError.self) { try await google.tool(md5: "AAAAAAAAAAAAAAAAAAAAAA==").install(into: target) { _ in } }
        #expect(google.downloads.withLock { $0 } == 1 && BrowserLocator.downloaded(in: target) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    @Test func offlineSaysSoAndInstallsNothing() async throws {
        let google = try FakeGoogle(), target = google.work.appending(path: "browser")
        defer { try? FileManager.default.removeItem(at: google.work) }
        var offline = try google.tool()
        offline.get = { _ in throw URLError(.notConnectedToInternet) }
        let asked = OSAllocatedUnfairLock(initialState: false)
        let error = await #expect(throws: ChatError.self) { try await offline.install(into: target) { _ in asked.withLock { $0 = true } } }
        #expect(error?.localizedDescription.contains("could not reach Google") == true && !asked.withLock { $0 })
    }
}

struct BrowserFallbackTests {
    private func browser(_ root: URL, fetch: (@Sendable (URL) async throws -> BrowserInstall)?, real: Bool = false) -> ChromiumBrowser {
        ChromiumBrowser(root: root.appending(path: "browser"), wantsRealProfile: { real }, support: root.appending(path: "support"), applications: [root.appending(path: "none")],
                        extraArguments: [], displays: { [] }, idleLimit: .seconds(600), fetchBrowser: fetch)
    }

    @Test(.timeLimit(.minutes(1))) func withNoBrowserAndNoOneToAskItStillSaysToInstallChrome() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let error = await #expect(throws: ChatError.self) { try await browser(root, fetch: nil).open(URL(string: "https://shop.test/")!, newTab: false) }
        #expect(error?.localizedDescription.contains("install Google Chrome") == true)
    }

    @Test(.timeLimit(.minutes(1))) func aDeclinedDownloadStartsNothingAndTheAnswerReachesTheModel() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let error = await #expect(throws: ChatError.self) { try await browser(root, fetch: { _ in throw ChatError.declined("You declined it.") }).open(URL(string: "https://shop.test/")!, newTab: false) }
        #expect(error?.localizedDescription.contains("declined") == true)
    }

    @Test(.timeLimit(.minutes(1))) func aDownloadedBrowserStartsOnACleanProfileEvenWhenLoginsAreWanted() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let google = try FakeGoogle()
        defer { try? FileManager.default.removeItem(at: google.work) }
        let installed = try await google.tool().install(into: root.appending(path: "stock")) { _ in }
        let browser = browser(root, fetch: { _ in installed }, real: true)
        let opening = Task { try await browser.open(URL(string: "https://shop.test/")!, newTab: false) }
        for _ in 0..<100 where await browser.processID == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await browser.processID != nil)
        await browser.close()
        _ = try? await opening.value
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "browser/real").path))
    }
}
