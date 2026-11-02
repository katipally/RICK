import CoreServices
import Foundation

/// What the index keeps out: hidden items, `Library`, app bundles (the Apps group lists those), dependency and build folders, and credential folders.
public struct FileIndexRules: Sendable {
    public static let junkFolders: Set<String> = ["node_modules", "Pods", "Carthage", "DerivedData", "build", "dist", "__pycache__", "site-packages", "venv"]
    /// Bundles that are one item to a person; the index lists them and does not look inside.
    static let packages: Set<String> = ["framework", "bundle", "plugin", "photoslibrary", "musiclibrary", "xcodeproj", "xcworkspace", "playground", "xcassets", "rtfd", "sparsebundle", "dsym", "appex", "xpc", "kext", "logicx", "fcpbundle", "imovielibrary"]

    let secretPaths: Set<String>

    public init(home: String, secretFolders: [String]) {
        secretPaths = Set(secretFolders.map { (home + "/" + $0).lowercased() })
    }

    /// O(1) per child; `path` is only looked at for directories, because every secret folder is one.
    func includes(name: String, path: String, isDirectory: Bool) -> Bool {
        guard !name.hasPrefix("."), name != "Library", !name.hasSuffix(".app"), !Self.junkFolders.contains(name) else { return false }
        return !isDirectory || !secretPaths.contains(path.lowercased())
    }

    func descends(into name: String) -> Bool { !Self.packages.contains((name as NSString).pathExtension.lowercased()) }
}

/// Holds the crawl and the event queue back while the Mac is hot or in Low Power Mode, and wakes on the system's own notifications, so a paused index costs no polling.
public struct IndexGate: Sendable {
    let isClear: @Sendable () -> Bool
    let waitForChange: @Sendable () async -> Void

    public init(isClear: @escaping @Sendable () -> Bool, waitForChange: @escaping @Sendable () async -> Void) {
        self.isClear = isClear
        self.waitForChange = waitForChange
    }

    public static let open = IndexGate(isClear: { true }, waitForChange: {})

    public static let system = IndexGate(
        isClear: { [.nominal, .fair].contains(ProcessInfo.processInfo.thermalState) && !ProcessInfo.processInfo.isLowPowerModeEnabled },
        waitForChange: {
            await withTaskGroup(of: Void.self) { group in
                for name in [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange] {
                    group.addTask { for await _ in NotificationCenter.default.notifications(named: name).map({ _ in () }) { return } }
                }
                await group.next()
                group.cancelAll()
            }
        })

    func clear() async {
        while !isClear(), !Task.isCancelled { await waitForChange() }
    }
}

struct FileStat {
    let dev: Int64, ino: Int64, size: Int64, mtime: Double
    let isDirectory: Bool

    /// Symlinks and special files are nil: the index lists real files and folders only.
    static func lstat(_ path: String) -> FileStat? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { return nil }
        return FileStat(dev: Int64(st.st_dev), ino: Int64(st.st_ino), size: Int64(st.st_size),
                        mtime: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9, isDirectory: kind == S_IFDIR)
    }
}

/// Where the last run's event stream ended, so a launch can replay what happened since instead of crawling everything.
/// `key` names the roots and the one volume under them: event ids only mean something on the volume that made them.
struct EventResume: Codable, Equatable {
    /// Past this the system may have dropped its event history, so a crawl is the safe answer.
    static let maxAge: TimeInterval = 7 * 86400
    let id: UInt64
    let key: String
    let at: Double

    func isUsable(key current: String?, now: Date) -> Bool {
        key == current && (0..<Self.maxAge).contains(now.timeIntervalSince1970 - at)
    }

    /// Nil when the roots span several volumes (their event ids are not comparable) or a volume has no identity.
    static func key(roots: [String]) -> String? {
        let volumes = roots.map { FileEventStream.volumeID(of: $0) }
        guard let first = volumes.first, let volume = first, volumes.allSatisfy({ $0 == volume }) else { return nil }
        return roots.joined(separator: "\n") + "|" + volume
    }
}

/// File-level FSEvents for some folders. Paths that need a rescan (events the kernel or the stream dropped) arrive with `rescan` true,
/// and `everything` when the whole history is untrustworthy (ids wrapped, a root moved).
final class FileEventStream: @unchecked Sendable {
    struct Event: Sendable { let path: String; let rescan: Bool; var everything = false; var id: UInt64 = 0 }
    static let latency: CFTimeInterval = 0.25
    private static let untrusted = FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged)
    private static let dropped = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
        | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)

    private let stream: FSEventStreamRef
    private let handler: Handler
    private final class Handler { let call: @Sendable ([Event]) -> Void; init(_ call: @escaping @Sendable ([Event]) -> Void) { self.call = call } }

    /// The persistent identity of the volume holding `path`; it changes when the volume is erased or replaced.
    static func volumeID(of path: String) -> String? {
        guard let device = FileStat.lstat(path)?.dev, let uuid = FSEventsCopyUUIDForDevice(dev_t(truncatingIfNeeded: device)) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// `since` replays the events after that id before going live; nil starts at now.
    init?(paths: [String], since: UInt64? = nil, handler: @escaping @Sendable ([Event]) -> Void) {
        guard !paths.isEmpty else { return nil }
        let box = Handler(handler)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, rawPaths, flags, ids in
            guard let info else { return }
            let paths = unsafeBitCast(rawPaths, to: NSArray.self) as? [String] ?? []
            let events = (0..<min(count, paths.count)).map { Event(path: paths[$0], rescan: flags[$0] & FileEventStream.dropped != 0, everything: flags[$0] & FileEventStream.untrusted != 0, id: ids[$0]) }
            Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue().call(events)
        }
        let options = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray, since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow), Self.latency, options) else { return nil }
        self.stream = stream
        self.handler = box
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "rick.file-index.events", qos: .utility))
        FSEventStreamStart(stream)
    }

    func stop() {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
