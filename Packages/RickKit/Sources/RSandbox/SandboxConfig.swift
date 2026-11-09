import Foundation
import RHome

/// The sandbox half of `RickSettings`. Read fresh for each use, so a change applies to the next task.
public struct SandboxConfig: Sendable, Equatable {
    public var enabled: Bool
    public var image: String
    public var maxVMs: Int
    public var keepVMs: Bool
    public var lumeURL: String
    public var sharedFolder: String?

    public init(_ settings: RickSettings = RickSettings()) {
        enabled = settings.sandboxEnabled; image = settings.sandboxImage; keepVMs = settings.sandboxKeepVMs
        maxVMs = min(max(settings.sandboxMaxVMs, 1), 2); lumeURL = settings.sandboxLumeURL; sharedFolder = settings.sandboxSharedFolder
    }

    /// Only this Mac's loopback is accepted: `lume serve` has no authentication, and a task VM is reachable only from the Mac that runs it.
    public var lumeBaseURL: URL? {
        guard let url = URL(string: lumeURL), url.scheme == "http", let host = url.host, ["localhost", "127.0.0.1", "::1"].contains(host) else { return nil }
        return url
    }

    /// The shared folder when one is set and exists, else nil.
    public var sharedFolderURL: URL? {
        guard let path = sharedFolder?.trimmingCharacters(in: .whitespacesAndNewlines), path.hasPrefix("/") else { return nil }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue ? URL(filePath: path) : nil
    }
}
