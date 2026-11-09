import Foundation
import ImageIO
import RHome
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import RTimeline

private func png(_ side: Int = 8) -> Data {
    let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    let out = NSMutableData()
    let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return out as Data
}

private final class Fake: FaviconNetwork {
    private let seen = Mutex<[String]>([])
    private let answers: [String: Data]
    private let offline: Bool

    init(_ answers: [String: Data] = [:], offline: Bool = false) {
        self.answers = answers
        self.offline = offline
    }

    var requests: [String] { seen.withLock { $0 } }

    func get(_ url: URL) async throws -> (data: Data, url: URL) {
        seen.withLock { $0.append(url.absoluteString) }
        if offline { throw URLError(.notConnectedToInternet) }
        guard let data = answers[url.absoluteString] else { throw FaviconStore.Failure.status(404) }
        return (data, url)
    }
}

private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("favicons-\(UUID().uuidString)", isDirectory: true) }

// MARK: Policy

@Test(arguments: [
    ("https://www.example.com/a/b?token=1#x", "www.example.com"), ("http://Example.COM:8080/", "example.com"), ("https://example.com./", "example.com"), ("https://xn--bcher-kva.example/", nil),
    ("https://localhost/", nil), ("http://localhost:3000/", nil), ("https://127.0.0.1/", nil), ("http://192.168.1.5/", nil), ("http://10.0.0.2/", nil), ("http://[::1]/", nil),
    ("http://2130706433/", nil), ("http://0x7f.1/", nil), ("http://intranet/", nil), ("http://wiki/", nil), ("http://nas.local/", nil), ("http://router.lan/", nil),
    ("http://printer.home.arpa/", nil), ("http://app.internal/", nil), ("http://site.test/", nil), ("ftp://example.com/", nil), ("file:///tmp/a.html", nil), ("about:blank", nil), (nil, nil)
] as [(String?, String?)])
func onlyPublicSitesHaveAnIconHost(_ address: String?, _ host: String?) {
    #expect(FaviconPolicy.publicHost(of: address) == host)
}

@Test func theSettingTheExclusionsAndPrivateWindowsDecideWhoMayBeAsked() {
    func policy(_ edit: (inout RickSettings) -> Void = { _ in }) -> FaviconPolicy {
        var settings = RickSettings()
        edit(&settings)
        return FaviconPolicy(settings: settings, ownBundleID: "com.rick.app")
    }
    #expect(policy().allows(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Docs"))
    #expect(!policy { $0.timelineSiteIcons = false }.allows(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Docs"))
    #expect(!policy { $0.timelineExcludedApps = ["com.google.chrome"] }.allows(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Docs"))
    #expect(!policy { $0.sensitiveApps = ["com.google.Chrome"] }.allows(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Docs"))
    #expect(!policy().allows(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Shopping - Incognito"))
    #expect(!policy().allows(bundleID: "com.apple.dt.Xcode", appName: "Xcode", windowTitle: "Docs"))
    #expect(!policy().allows(bundleID: "com.rick.app", appName: "Rick", windowTitle: "Docs"))
    #expect(RickSettings().timelineSiteIcons)
}

@Test func privateAddressesAreRecognized() {
    for address in [[0, 0, 0, 0], [10, 1, 2, 3], [100, 64, 0, 1], [127, 0, 0, 1], [169, 254, 1, 1], [172, 16, 0, 1], [172, 31, 255, 1], [192, 168, 0, 1], [224, 0, 0, 1], [255, 255, 255, 255]] as [[UInt8]] {
        #expect(SiteNetwork.isPrivate(v4: address), "\(address)")
    }
    for address in [[8, 8, 8, 8], [172, 32, 0, 1], [100, 128, 0, 1], [1, 1, 1, 1], [93, 184, 216, 34]] as [[UInt8]] { #expect(!SiteNetwork.isPrivate(v4: address), "\(address)") }
    func v6(_ head: [UInt8], tail: [UInt8] = []) -> [UInt8] { head + [UInt8](repeating: 0, count: 16 - head.count - tail.count) + tail }
    #expect(SiteNetwork.isPrivate(v6: v6([], tail: [1])))
    #expect(SiteNetwork.isPrivate(v6: v6([])))
    #expect(SiteNetwork.isPrivate(v6: v6([0xFE, 0x80])))
    #expect(SiteNetwork.isPrivate(v6: v6([0xFD, 0x12])))
    #expect(SiteNetwork.isPrivate(v6: v6([0xFF, 0x02])))
    #expect(SiteNetwork.isPrivate(v6: v6([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 127, 0, 0, 1])))
    #expect(!SiteNetwork.isPrivate(v6: v6([0x26, 0x06, 0x47, 0x00])))
    #expect(!SiteNetwork.isPrivate(v6: v6([0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0, 8, 8, 8, 8])))
    #expect(SiteNetwork.isPrivate(v6: v6([0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0, 10, 0, 0, 1])))
}

// MARK: Fetching

@Test func aDeclaredIconIsFetchedFromTheSiteAloneAndKeptOnDisk() async throws {
    let page = #"<html><head><link rel="stylesheet" href="/a.css"><link rel="icon" href="/small.png"><link rel="apple-touch-icon" href="/touch.png"></head></html>"#
    let network = Fake(["https://example.com/": Data(page.utf8), "https://example.com/touch.png": png(180)])
    let directory = folder()
    let store = FaviconStore(directory: directory, network: network)
    let file = try #require(await store.icon(for: "Example.com", fetching: true))
    #expect(file.deletingLastPathComponent() == directory && file.lastPathComponent == "example.com.png")
    #expect(network.requests == ["https://example.com/", "https://example.com/touch.png"])
    let size = CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }?[kCGImagePropertyPixelWidth] as? Int
    #expect(size == FaviconStore.iconEdge)
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    #expect(await store.icon(for: "example.com", fetching: false) == file)
    #expect(network.requests.count == 2)
}

@Test func theFaviconFileIsTheFallbackWhenThePageDeclaresNone() async throws {
    let network = Fake(["https://example.com/": Data("<html></html>".utf8), "https://example.com/favicon.ico": png()])
    #expect(await FaviconStore(directory: folder(), network: network).icon(for: "example.com", fetching: true) != nil)
    #expect(network.requests == ["https://example.com/", "https://example.com/favicon.ico"])
}

@Test func nothingIsAskedForLocalHostsOrWithFetchingOff() async {
    let network = Fake(["https://localhost/favicon.ico": png(), "https://example.com/favicon.ico": png()])
    let store = FaviconStore(directory: folder(), network: network)
    for host in ["localhost", "127.0.0.1", "192.168.1.5", "nas.local", "intranet", "[::1]", "10.0.0.1", ""] { #expect(await store.icon(for: host, fetching: true) == nil) }
    #expect(await store.icon(for: "example.com", fetching: false) == nil)
    #expect(network.requests.isEmpty)
}

@Test func aSiteWithoutAnIconIsNotAskedAgainForAWeek() async {
    let clock = Mutex(Date())
    let network = Fake()
    let store = FaviconStore(directory: folder(), network: network, now: { clock.withLock { $0 } })
    #expect(await store.icon(for: "example.com", fetching: true) == nil)
    let asked = network.requests.count
    #expect(asked >= 2)
    #expect(await store.icon(for: "example.com", fetching: true) == nil)
    #expect(network.requests.count == asked)
    clock.withLock { $0 += FaviconStore.missMemory + 1 }
    #expect(await store.icon(for: "example.com", fetching: true) == nil)
    #expect(network.requests.count == 2 * asked)
}

@Test func offlineMakesOneAttemptThenWaitsInsteadOfStorming() async {
    let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    let network = Fake(offline: true)
    let store = FaviconStore(directory: folder(), network: network, now: { clock.withLock { $0 } })
    for host in ["a.example.com", "b.example.com", "c.example.com", "a.example.com"] { #expect(await store.icon(for: host, fetching: true) == nil) }
    #expect(network.requests == ["https://a.example.com/"])
    clock.withLock { $0 += FaviconStore.offlineRetryAfter + 1 }
    #expect(await store.icon(for: "b.example.com", fetching: true) == nil)
    #expect(network.requests == ["https://a.example.com/", "https://b.example.com/"])
    #expect(await store.icon(for: "a.example.com", fetching: true) == nil)
    #expect(network.requests.count == 2)
}

@Test func simultaneousAsksForOneHostShareOneFetch() async {
    let network = Fake(["https://example.com/": Data("<html></html>".utf8), "https://example.com/favicon.ico": png()])
    let store = FaviconStore(directory: folder(), network: network)
    let found = await withTaskGroup(of: URL?.self) { group in
        for _ in 0..<5 { group.addTask { await store.icon(for: "example.com", fetching: true) } }
        return await group.reduce(into: [URL?]()) { $0.append($1) }
    }
    #expect(found.allSatisfy { $0 != nil })
    #expect(network.requests.count == 2)
}

@Test func declaredLinksKeepOnlyPublicHttpsPicturesTouchIconsFirst() {
    let base = URL(string: "https://example.com/dir/page")!
    let html = """
    <LINK REL="shortcut icon" HREF='/a.ico'><link rel=icon href=b.png><link rel="apple-touch-icon-precomposed" href="https://cdn.example.net/t.png">
    <link rel="icon" href="http://example.com/insecure.png"><link rel="icon" href="https://127.0.0.1/x.png"><link rel="icon" href="/vector.svg"><link rel="mask-icon" href="/m.svg">
    <link rel="stylesheet" href="/s.css">
    """
    #expect(FaviconStore.iconLinks(in: html, base: base).map(\.absoluteString) == ["https://cdn.example.net/t.png", "https://example.com/a.ico", "https://example.com/dir/b.png"])
}

@Test func somethingThatIsNotAPictureIsNotKept() async {
    let network = Fake(["https://example.com/": Data("<html></html>".utf8), "https://example.com/favicon.ico": Data("<html>not an icon</html>".utf8)])
    #expect(await FaviconStore(directory: folder(), network: network).icon(for: "example.com", fetching: true) == nil)
}

// MARK: Deletion and retention

private let noon = Date(timeIntervalSince1970: 1_800_000_000)

private func rig() async throws -> (store: TimelineStore, network: Fake, directory: URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("timeline-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let network = Fake(["https://old.example.com/favicon.ico": png(), "https://new.example.com/favicon.ico": png(), "https://old.example.com/": Data("<html></html>".utf8), "https://new.example.com/": Data("<html></html>".utf8)])
    let store = TimelineStore(database: try .inMemory(), directory: directory, embedder: nil, favicons: FaviconStore(directory: directory.appendingPathComponent("favicons"), network: network))
    return (store, network, directory)
}

private func visit(_ store: TimelineStore, _ directory: URL, host: String, at time: Date) async throws -> Int64 {
    let segment = try await store.openSegment(NewSegment(bundleID: "com.google.Chrome", appName: "Chrome", windowTitle: "Page", url: "https://\(host)/path", displayID: 1, start: time))
    let path = "\(TimelineStore.dayFolder(for: time))/\(Int(time.timeIntervalSince1970 * 1000)).heic"
    let url = directory.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8))
    _ = try await store.insertFrame(NewFrame(time: time, segmentID: segment, trigger: "test", text: nil, textSource: .none, width: 10, height: 10, still: path))
    return segment
}

private func icons(_ directory: URL) -> Set<String> {
    Set(((try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("favicons").path)) ?? []).filter { $0.hasSuffix(".png") })
}

@Test func retentionDropsTheIconsOfSitesNoSegmentNamesAnyMore() async throws {
    let (store, _, directory) = try await rig()
    _ = try await visit(store, directory, host: "old.example.com", at: noon - 20 * 86_400)
    _ = try await visit(store, directory, host: "new.example.com", at: noon)
    for host in ["old.example.com", "new.example.com"] { #expect(await store.favicons.icon(for: host, fetching: true) != nil) }
    #expect(icons(directory) == ["old.example.com.png", "new.example.com.png"])
    try await store.enforceRetention(days: 14, now: noon)
    #expect(icons(directory) == ["new.example.com.png"])
}

@Test func deletingASegmentOrARangeDropsItsSiteIconUnlessAnotherSegmentKeepsIt() async throws {
    let (store, _, directory) = try await rig()
    let first = try await visit(store, directory, host: "old.example.com", at: noon - 3_600)
    _ = try await visit(store, directory, host: "old.example.com", at: noon - 60)
    let other = try await visit(store, directory, host: "new.example.com", at: noon)
    for host in ["old.example.com", "new.example.com"] { _ = await store.favicons.icon(for: host, fetching: true) }
    try await store.deleteSegment(first)
    #expect(icons(directory) == ["old.example.com.png", "new.example.com.png"])
    try await store.deleteSegment(other)
    #expect(icons(directory) == ["old.example.com.png"])
    try await store.delete(in: DateInterval(start: noon - 7_200, end: noon + 1))
    #expect(icons(directory).isEmpty)
}
