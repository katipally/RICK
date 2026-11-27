import AppKit
import CoreServices
import Foundation
import Synchronization
import RToolsCore

/// File search through Spotlight: names, and words inside files when asked. Spotlight keeps its own index, so nothing here crawls, watches or reads files beyond a few snippets.
/// MDQuery runs synchronously on any thread without a run loop, which fits an async caller better than NSMetadataQuery, and `MDQueryStop` ends a query still gathering.
public struct SpotlightSearch: Sendable {
    public struct Item: Sendable, Equatable {
        public var path: String, name: String
        public var isDirectory: Bool
        public var size: Int64
        public var modified: Date

        public init(path: String, name: String, isDirectory: Bool = false, size: Int64 = 0, modified: Date = .distantPast) {
            self.path = path; self.name = name; self.isDirectory = isDirectory; self.size = size; self.modified = modified
        }
    }

    /// Runs one Spotlight predicate over some folders and returns at most `cap` items, partial ones if `timeout` ends the query first; nothing when Spotlight cannot answer.
    public typealias Source = @Sendable (_ predicate: String, _ scopes: [String], _ cap: Int, _ timeout: Duration) async -> [Item]

    /// Items read per query before the junk filter, since Spotlight indexes dependency and build folders and cannot leave them out. An uncapped query over a home folder took 21 s.
    /// The home folder is searched as its visible top-level folders, so the cap is spent on places worth searching rather than on `Library` and `node_modules`.
    static let candidateCap = 800
    /// Items read from iCloud Drive and from external volumes, each searched on its own so a big home folder cannot crowd them out.
    static let sideCap = 200
    static let maxWords = 8
    static let snippetFiles = 5
    static let snippetBytes = 64 * 1024
    static let snippetBudget = Duration.milliseconds(100)

    let home: String
    let source: Source
    let rules: FileSearchRules

    public init(home: String = NSHomeDirectory(), source: @escaping Source = SpotlightSearch.live) {
        self.home = home
        self.source = source
        rules = FileSearchRules(home: home, secretFolders: FilePaths.secretFolders)
    }

    var cloud: String { home + "/Library/Mobile Documents/com~apple~CloudDocs" }

    /// The home folder's visible children, read again only when the folder's modification date changes, which every added, removed or renamed child changes.
    private struct HomeListing: Sendable {
        let stamp: Double
        let folders: [String]
        let children: [(name: String, isDirectory: Bool)]
    }

    private static let homeListings = Mutex<[String: HomeListing]>([:])

    /// Nil when the home folder cannot be listed. O(1) when nothing changed, O(children) stats otherwise.
    private func homeListing() -> HomeListing? {
        guard let stamp = FileStat.lstat(home)?.mtime else { return nil }
        if let cached = Self.homeListings.withLock({ $0[home] }), cached.stamp == stamp { return cached }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: home) else { return nil }
        var folders: [String] = [], children: [(name: String, isDirectory: Bool)] = []
        for name in names {
            let path = home + "/" + name
            guard let stat = FileStat.lstat(path), rules.includes(name: name, path: path, isDirectory: stat.isDirectory) else { continue }
            children.append((name, stat.isDirectory))
            if stat.isDirectory, rules.descends(into: name) { folders.append(path) }
        }
        let listing = HomeListing(stamp: stamp, folders: folders.sorted(), children: children)
        Self.homeListings.withLock { $0[home] = listing }
        return listing
    }

    /// Visible items sitting directly in the home folder whose name holds every word. Spotlight only sees them through the home folder itself, which is too wide to scope to.
    private func homeChildren(_ listing: HomeListing?, matching words: [String]) -> [Item] {
        let words = words.map(\.folded)
        return (listing?.children ?? []).filter { child in
            let name = child.name.folded
            return words.allSatisfy { name.contains($0) }
        }.compactMap { child in
            let path = home + "/" + child.name
            return FileStat.lstat(path).map { Item(path: path, name: child.name, isDirectory: child.isDirectory, size: $0.size, modified: Date(timeIntervalSince1970: $0.mtime)) }
        }
    }

    // MARK: - Search

    /// Best matches for `query`, best first: files whose name holds every word, then (with `inside`) files that hold every word in their text. `scope` limits results to a folder.
    /// The two queries run side by side. A name query gets 500 ms and a content query 150 ms when interactive, 4 s and 3 s when thorough. Cancelling the caller stops both.
    /// Ranking is O(n log n) for the n items read. Interactive searches add a one-line snippet to the top few content hits.
    public func search(_ query: String, under scope: String? = nil, limit: Int = 50, mode: FileSearchMode = .interactive, inside: Bool = true) async -> [FileHit] {
        let words = Self.terms(query)
        guard !words.isEmpty, limit > 0 else { return [] }
        let thorough = mode == .thorough, listing = scope == nil ? homeListing() : nil, legs = legs(under: scope, listing)
        // A word of punctuation only, such as "(((", would match every text file as a word prefix.
        let textWords = words.filter { $0.contains { $0.isLetter || $0.isNumber } }
        let content = inside && (thorough ? !textWords.isEmpty : textWords.contains { $0.count >= 3 })
        async let named = gather(Self.namePredicate(words), legs, timeout: thorough ? .seconds(4) : .milliseconds(500))
        async let inFiles = content ? gather(Self.contentPredicate(textWords), legs, timeout: thorough ? .seconds(3) : .milliseconds(150)) : []
        let (byName, byContent) = await (named, inFiles)
        guard !Task.isCancelled else { return [] }
        let hits = rank(byName: byName + homeChildren(listing, matching: words), byContent: byContent, words: Self.terms(query.folded), limit: limit, under: scope)
        return thorough ? hits : await withSnippets(hits, words: words)
    }

    private func legs(under scope: String?, _ listing: HomeListing?) -> [(scopes: [String], cap: Int)] {
        if let scope { return [([scope], Self.candidateCap)] }
        let folders = listing?.folders ?? []
        var legs = [(folders.isEmpty ? [home] : folders, Self.candidateCap)]
        if FileManager.default.fileExists(atPath: cloud) { legs.append(([cloud], Self.sideCap)) }
        let volumes = Self.localVolumes()
        if !volumes.isEmpty { legs.append((volumes, Self.sideCap)) }
        return legs
    }

    private func gather(_ predicate: String, _ legs: [(scopes: [String], cap: Int)], timeout: Duration) async -> [Item] {
        await withTaskGroup(of: [Item].self) { group in
            for leg in legs { group.addTask { await source(predicate, leg.scopes, leg.cap, timeout) } }
            return await group.reduce(into: []) { $0 += $1 }
        }
    }

    private static let volumes = Mutex<[String]?>(nil)

    /// NSWorkspace posts mounts and unmounts on its own center, not the default one.
    private static let volumeWatch: Void = {
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil) { _ in volumes.withLock { $0 = nil } }
        }
    }()

    /// Every external volume that is local and mounted, listed again only after a mount or unmount.
    static func localVolumes() -> [String] {
        _ = volumeWatch
        return volumes.withLock { cached in
            if let cached { return cached }
            let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeIsInternalKey, .volumeIsRootFileSystemKey]
            let found = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []).filter {
                let values = try? $0.resourceValues(forKeys: Set(keys))
                return values?.volumeIsLocal == true && values?.volumeIsInternal == false && values?.volumeIsRootFileSystem == false
            }.map(\.path)
            cached = found
            return found
        }
    }

    /// Whether Spotlight answers at all: an app folder it would surely list. Only a yes is remembered, so a Mac with indexing off pays one fast query per empty search.
    public static func isAnswering() async -> Bool {
        if answering.withLock({ $0 }) { return true }
        let apps = await live(#"kMDItemContentType == "com.apple.application-bundle""#, ["/Applications", "/System/Applications"], 1, .seconds(2))
        if !apps.isEmpty { answering.withLock { $0 = true } }
        return !apps.isEmpty
    }

    private static let answering = Mutex(false)

    // MARK: - Query text

    /// The words of a query: split at whitespace and at `*`. A `*` cannot be matched literally under the case and accent flags, so it separates words instead of becoming a wildcard.
    static func terms(_ query: String) -> [String] {
        Array(query.split(whereSeparator: { $0.isWhitespace || $0 == "*" }).prefix(maxWords).map(String.init))
    }

    /// Inside a quoted Spotlight string only a quote and a backslash are special once `*` is gone.
    static func escape(_ word: String) -> String { word.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") }

    static func namePredicate(_ words: [String]) -> String { words.map { "kMDItemFSName == \"*\(escape($0))*\"cd" }.joined(separator: " && ") }

    /// Each word is matched as the start of a word in the text.
    static func contentPredicate(_ words: [String]) -> String { words.map { "kMDItemTextContent == \"\(escape($0))*\"cdw" }.joined(separator: " && ") }

    // MARK: - Filter and rank

    /// Where `path` is measured from: iCloud Drive, the home folder, a volume, or the filesystem root.
    func root(of path: String, under scope: String? = nil) -> String {
        if let scope {
            let base = scope.hasSuffix("/") ? String(scope.dropLast()) : scope
            if path.hasPrefix(base + "/") { return base }
        }
        if path.hasPrefix(cloud + "/") { return cloud }
        if path.hasPrefix(home + "/") { return home }
        if path.hasPrefix("/Volumes/") { return "/Volumes/" + (path.dropFirst(9).split(separator: "/").first.map(String.init) ?? "") }
        return ""
    }

    /// The index's own rules on every folder below the root: no hidden items, `Library`, app bundles, dependency and build folders, credential folders, or the insides of packages.
    /// iCloud Drive is judged from its own root, so living under `Library` does not hide it. A search under a `scope` judges only what lies below it, since the person chose that folder. O(depth).
    func isVisible(_ item: Item, under scope: String? = nil) -> Bool {
        let root = root(of: item.path, under: scope)
        let parts = item.path.dropFirst(root.count).split(separator: "/")
        var path = root
        for (index, part) in parts.enumerated() {
            let name = String(part), last = index == parts.count - 1
            path += "/" + name
            guard rules.includes(name: name, path: path, isDirectory: !last || item.isDirectory), last || rules.descends(into: name) else { return false }
        }
        return !parts.isEmpty
    }

    /// Name hits lead, scored as the index scored them: coverage of the query words, a name that starts with the first word, an exact name, how much of the name the query is,
    /// recent edits and shallow paths. A file found only by its text has no name bonus, so it follows. `words` are folded.
    func rank(byName: [Item], byContent: [Item], words: [String], limit: Int, under scope: String? = nil, now: Date = Date()) -> [FileHit] {
        var found: [String: (item: Item, named: Bool)] = [:]
        for item in byContent { found[item.path] = (item, false) }
        for item in byName { found[item.path] = (item, true) }
        let queryLength = Double(words.reduce(0) { $0 + $1.count })
        let hits = found.values.filter { isVisible($0.item, under: scope) }.map { item, named -> FileHit in
            let folded = item.name.folded, nameWords = Self.tokens(item.name)
            let coverage = Double(words.filter { folded.contains($0) }.count) / Double(words.count)
            let stem = item.isDirectory ? nameWords : Self.tokens((item.name as NSString).deletingPathExtension)
            let nameBonus = folded.hasPrefix(words[0]) ? 1.0 : (nameWords.contains { $0.hasPrefix(words[0]) } ? 0.5 : 0)
            let specificity = min(queryLength / Double(max(stem.reduce(0) { $0 + $1.count }, 1)), 1)
            let depth = Double(item.path.dropFirst(root(of: item.path, under: scope).count).utf8.count { $0 == UInt8(ascii: "/") })
            let recency = 0.3 / (1 + max(now.timeIntervalSince(item.modified), 0) / (90 * 86_400))
            let score = 2.0 * pow(coverage, 1.5) + (coverage > 0 ? nameBonus + (stem == words ? 2.0 : 0) + 0.5 * specificity : 0) + recency - 0.1 * depth
            return FileHit(path: item.path, name: item.name, isDirectory: item.isDirectory, size: item.size, modified: item.modified, score: score, via: named ? .name : .content)
        }
        // Spotlight can name a file that has since gone; one lstat each, only until the list is full.
        var kept: [FileHit] = []
        for hit in hits.sorted(by: { ($0.score, $1.path.utf8.count) > ($1.score, $0.path.utf8.count) }) where access(hit.path, F_OK) == 0 {
            kept.append(hit)
            if kept.count == limit { break }
        }
        return kept
    }

    static func tokens(_ text: String) -> [String] { text.folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init) }

    // MARK: - Snippets

    /// The top content hits get the passage that matched. The reads run one after another and stop when the budget is spent, so a slow volume costs at most one read past it.
    private func withSnippets(_ hits: [FileHit], words: [String]) async -> [FileHit] {
        let wanted = hits.indices.filter { hits[$0].via == .content }.prefix(Self.snippetFiles)
        guard !wanted.isEmpty else { return hits }
        let paths = wanted.map { hits[$0].path }
        let reading = Task.detached(priority: .userInitiated) {
            let deadline = ContinuousClock.now + Self.snippetBudget
            var found: [String?] = []
            for path in paths { found.append(!Task.isCancelled && ContinuousClock.now < deadline ? Self.snippet(at: path, words: words) : nil) }
            return found
        }
        let snippets = await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
        var result = hits
        for (index, snippet) in zip(wanted, snippets) { result[index] = hits[index].with(score: hits[index].score, snippet: snippet) }
        return result
    }

    /// One line around the first word found in the first `snippetBytes` of a text, code or HTML file. Credentials, placeholders, binary and huge files give nothing.
    static func snippet(at path: String, words: [String]) -> String? {
        let url = URL(fileURLWithPath: path)
        guard let kind = ContentExtractor.kind(of: url.lastPathComponent), kind == .text || kind == .code || kind == .html,
              let text = try? ContentExtractor.extractInProcess(url, limit: snippetBytes).text,
              let match = words.compactMap({ text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) }).min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        let start = text.index(match.lowerBound, offsetBy: -80, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: 120, limitedBy: text.endIndex) ?? text.endIndex
        return FileHit.excerpt(String(text[start..<end]))
    }
}

private extension String {
    var folded: String { folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
}

// MARK: - MDQuery

extension SpotlightSearch {
    public static let live: Source = { predicate, scopes, cap, timeout in
        let run = MetadataRun()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: run.execute(predicate, scopes, cap, timeout)) }
            }
        } onCancel: { run.stop() }
    }
}

/// One synchronous MDQuery that another thread can stop: when the caller is cancelled or the timeout passes, gathering ends and what arrived so far is returned.
private final class MetadataRun: @unchecked Sendable {
    private let lock = NSLock()
    private var query: MDQuery?
    private var stopped = false

    func stop() {
        lock.lock()
        stopped = true
        let running = query
        lock.unlock()
        if let running { MDQueryStop(running) }
    }

    func execute(_ predicate: String, _ scopes: [String], _ cap: Int, _ timeout: Duration) -> [SpotlightSearch.Item] {
        let attributes = [kMDItemFSName, kMDItemFSSize, kMDItemFSContentChangeDate, kMDItemContentType] as CFArray
        guard let query = MDQueryCreate(nil, predicate as CFString, attributes, nil) else { return [] }
        MDQuerySetSearchScope(query, scopes as CFArray, 0)
        MDQuerySetMaxCount(query, cap)
        lock.lock()
        self.query = query
        let cancelled = stopped
        lock.unlock()
        guard !cancelled else { return [] }
        let timer = DispatchWorkItem { [self] in stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18, execute: timer)
        defer { timer.cancel() }
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        func value(_ name: CFString, _ index: CFIndex) -> AnyObject? {
            MDQueryGetAttributeValueOfResultAtIndex(query, name, index).map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
        }
        return (0..<MDQueryGetResultCount(query)).compactMap { index in
            let item = Unmanaged<MDItem>.fromOpaque(MDQueryGetResultAtIndex(query, index)!).takeUnretainedValue()
            guard var path = MDItemCopyAttribute(item, kMDItemPath) as? String else { return nil }
            // Spotlight reports the data volume's firmlink target, which is not a path anything else uses.
            if path.hasPrefix("/System/Volumes/Data/") { path.removeFirst("/System/Volumes/Data".count) }
            return SpotlightSearch.Item(path: path, name: value(kMDItemFSName, index) as? String ?? (path as NSString).lastPathComponent,
                                        isDirectory: value(kMDItemContentType, index) as? String == "public.folder",
                                        size: (value(kMDItemFSSize, index) as? NSNumber)?.int64Value ?? 0,
                                        modified: value(kMDItemFSContentChangeDate, index) as? Date ?? .distantPast)
        }
    }
}
