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
