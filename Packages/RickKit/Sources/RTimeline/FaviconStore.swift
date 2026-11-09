import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Where a site's icon is fetched from. A request answers with the body and the address it ended at, and throws `FaviconStore.Failure.status` for a non-success reply.
public protocol FaviconNetwork: Sendable {
    func get(_ url: URL) async throws -> (data: Data, url: URL)
}

/// Site icons kept on disk, one PNG per host, under the timeline folder so deleting or expiring the timeline takes them along.
/// An icon is asked of the site itself (its declared icon link, else `/favicon.ico`, over https), never of a third-party service, and only for the host: the
/// path and query of the page that was open are never sent. A miss is remembered, so a site without an icon is not asked again for a week.
public actor FaviconStore {
    public enum Failure: Error { case status(Int) }

    /// How long a site known to have no icon is left alone, in seconds.
    static let missMemory: TimeInterval = 7 * 86_400
    /// How long a failed attempt (offline, a timeout) is not repeated for that host, and for every host when the Mac looked offline.
    static let retryAfter: TimeInterval = 600
    static let offlineRetryAfter: TimeInterval = 60
    /// Edge of the stored icon, in pixels: sharp at 16 points on a 2x screen with room to spare.
    static let iconEdge = 64
    private static let simultaneous = 3
    private static let candidateLimit = 3

    private let directory: URL
    private let network: any FaviconNetwork
    private let now: @Sendable () -> Date
    private var inFlight: [String: Task<URL?, Never>] = [:]
    private var failedAt: [String: Date] = [:]
    private var offlineUntil = Date.distantPast
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(directory: URL, network: any FaviconNetwork = SiteNetwork(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.network = network
        self.now = now
    }

    /// The stored icon for `host`, asking the site once when `fetching` and nothing is stored. Nil when the host is not a public site, has no icon, or could not be reached.
    public func icon(for host: String, fetching: Bool) async -> URL? {
        let host = host.lowercased()
        guard FaviconPolicy.isPublicName(host) else { return nil }
        let file = file(host, "png")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        guard fetching, !remembersMiss(host), failedAt[host].map({ now().timeIntervalSince($0) >= Self.retryAfter }) ?? true, now() >= offlineUntil else { return nil }
        if let running = inFlight[host] { return await running.value }
        let task = Task { await self.fetch(host) }
        inFlight[host] = task
        let found = await task.value
        inFlight[host] = nil
        return found
    }

    /// Deletes the icons of hosts not in `hosts`. O(files).
    public func prune(keeping hosts: Set<String>) {
        for entry in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] where !hosts.contains(entry.deletingPathExtension().lastPathComponent) {
            try? FileManager.default.removeItem(at: entry)
        }
        failedAt = failedAt.filter { hosts.contains($0.key) }
    }

    public var isEmpty: Bool { ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).isEmpty }

    // MARK: Fetching

    private enum Outcome { case saved(URL), missing, failed }

    private func fetch(_ host: String) async -> URL? {
        await acquire()
        defer { release() }
        switch await download(host) {
        case .saved(let file): return file
        case .missing: write(Data(), to: file(host, "none"))
        case .failed: failedAt[host] = now()
        }
        return nil
    }

    private func download(_ host: String) async -> Outcome {
        var candidates: [URL] = []
        var transport = false
        do {
            let (page, final) = try await network.get(URL(string: "https://\(host)/")!)
            candidates = Self.iconLinks(in: String(decoding: page, as: UTF8.self), base: final)
        } catch Failure.status {
        } catch { transport = true }
        if transport { return failure() }
        let fallback = URL(string: "https://\(host)/favicon.ico")!
        for candidate in (candidates + [fallback]).uniqued().prefix(Self.candidateLimit + 1) {
            do {
                let (data, _) = try await network.get(candidate)
                if let png = Self.normalized(data) {
                    let file = file(host, "png")
                    return write(png, to: file) ? .saved(file) : .failed
                }
            } catch Failure.status {
            } catch { return failure() }
        }
        return .missing
    }

    /// A thrown transport error means offline or unreachable: every host waits a minute, so a scrubber full of sites does not retry in a storm.
    private func failure() -> Outcome {
        offlineUntil = now().addingTimeInterval(Self.offlineRetryAfter)
        return .failed
    }

    private func acquire() async {
        if active < Self.simultaneous { active += 1 } else { await withCheckedContinuation { waiting.append($0) } }
    }

    private func release() {
        if waiting.isEmpty { active -= 1 } else { waiting.removeFirst().resume() }
    }

    // MARK: Files

    private func file(_ host: String, _ ext: String) -> URL { directory.appendingPathComponent(host + "." + ext) }

    private func remembersMiss(_ host: String) -> Bool {
        let marker = file(host, "none")
        guard let stamp = (try? marker.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return false }
        return now().timeIntervalSince(stamp) < Self.missMemory
    }

    @discardableResult
    private func write(_ data: Data, to file: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { return false }
    }

    // MARK: Parsing

    /// The icons a page declares, `apple-touch-icon` first (it is the sharpest), then `icon` and `shortcut icon`, in page order. Only https, public hosts, and
    /// not SVG (which this decoder cannot read). O(length of the page).
    static func iconLinks(in html: String, base: URL) -> [URL] {
        var touch: [URL] = [], plain: [URL] = []
        for tag in html.prefix(262_144).matches(of: /<link\b[^>]*>/.ignoresCase()) {
            let attributes = attributes(of: String(tag.output))
            let rel = (attributes["rel"] ?? "").lowercased().split(whereSeparator: \.isWhitespace)
            let isTouch = rel.contains { $0.hasPrefix("apple-touch-icon") }
            guard isTouch || rel.contains("icon"), let href = attributes["href"], !href.isEmpty,
                  let url = URL(string: href, relativeTo: base)?.absoluteURL, url.scheme?.lowercased() == "https", url.pathExtension.lowercased() != "svg",
                  let host = url.host()?.lowercased(), FaviconPolicy.isPublicName(host) else { continue }
            if isTouch { touch.append(url) } else { plain.append(url) }
        }
        return touch + plain
    }

    private static func attributes(of tag: String) -> [String: String] {
        var found: [String: String] = [:]
        for match in tag.matches(of: /([a-zA-Z][\w-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>"']+))/) {
            let name = match.output.1.lowercased()
            if found[name] == nil { found[name] = String(match.output.2 ?? match.output.3 ?? match.output.4 ?? "") }
        }
        return found
    }

    /// The largest picture in `data` (an .ico holds several), scaled to `iconEdge` and written as PNG; nil when it is not an image.
    static func normalized(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        let width = { (index: Int) -> Int in ((CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int) ?? 0 }
        let largest = (0..<CGImageSourceGetCount(source)).max { width($0) < width($1) } ?? 0
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: iconEdge]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, largest, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
