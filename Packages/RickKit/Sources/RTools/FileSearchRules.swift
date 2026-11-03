import Foundation

/// What file search keeps out: hidden items, `Library`, app bundles (the Apps group lists those), dependency and build folders, and credential folders.
public struct FileSearchRules: Sendable {
    public static let junkFolders: Set<String> = ["node_modules", "Pods", "Carthage", "DerivedData", "build", "dist", "__pycache__", "site-packages", "venv"]
    /// Bundles that are one item to a person; search lists them and does not look inside.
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

struct FileStat {
    let size: Int64, mtime: Double
    let isDirectory: Bool
    /// A placeholder (iCloud Drive, File Providers): listing a folder like this, or reading a file, downloads it.
    var isDataless = false

    /// Symlinks and special files are nil: search lists real files and folders only.
    static func lstat(_ path: String) -> FileStat? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { return nil }
        return FileStat(size: Int64(st.st_size),
                        mtime: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9, isDirectory: kind == S_IFDIR,
                        isDataless: st.st_flags & UInt32(SF_DATALESS) != 0)
    }
}
