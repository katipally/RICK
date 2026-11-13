import Foundation

/// A Chromium browser Rick's extension can run in, with where that browser reads native messaging host manifests.
public struct ExtensionTarget: Sendable, Equatable {
    /// What the extension reports as its browser.
    public let key: String
    /// The app's name, which is its folder `<name>.app`.
    public let name: String
    /// What the app's Info.plist says, so a renamed or look-alike app is not taken for it.
    let bundleID: String
    /// Under `~/Library/Application Support`.
    let folder: String

    public static let all = [
        ExtensionTarget(key: "chrome", name: "Google Chrome", bundleID: "com.google.Chrome", folder: "Google/Chrome"),
        ExtensionTarget(key: "edge", name: "Microsoft Edge", bundleID: "com.microsoft.edgemac", folder: "Microsoft Edge"),
        ExtensionTarget(key: "brave", name: "Brave Browser", bundleID: "com.brave.Browser", folder: "BraveSoftware/Brave-Browser"),
        ExtensionTarget(key: "chromium", name: "Chromium", bundleID: "org.chromium.Chromium", folder: "Chromium"),
        ExtensionTarget(key: "vivaldi", name: "Vivaldi", bundleID: "com.vivaldi.Vivaldi", folder: "Vivaldi"),
        ExtensionTarget(key: "arc", name: "Arc", bundleID: "company.thebrowser.Browser", folder: "Arc/User Data")
    ]

    public static func installed(in applications: [URL]? = nil) -> [ExtensionTarget] {
        let folders = applications ?? BrowserLocator.defaultFolders
        return all.filter { target in
            folders.contains { NSDictionary(contentsOf: $0.appending(path: "\(target.name).app/Contents/Info.plist"))?["CFBundleIdentifier"] as? String == target.bundleID }
        }
    }

    /// The browser whose app runs the program at `path`, for a browser that reports itself as another one.
    static func running(at path: String) -> ExtensionTarget? { all.first { path.contains("/\($0.name).app/") } }
}

/// Writes and removes the native messaging host manifest in each installed browser, which is how a browser learns that Rick's extension may start `rick nm-host`.
public struct ExtensionInstaller: Sendable {
    /// The id the `key` in Extension/manifest.json gives an unpacked install, which `allowed_origins` needs to be stable.
    public static let extensionID = "pbejopgbgpkjphcgbpphhemhjkpkmnod"
    static let manifestName = ExtensionHost.hostName + ".json"

    let helper: URL
    let support: URL
    let applications: [URL]?

    public init(helper: URL, support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0], applications: [URL]? = nil) {
        self.helper = helper; self.support = support; self.applications = applications
    }

    private func manifest(_ target: ExtensionTarget) -> URL {
        support.appending(path: "\(target.folder)/NativeMessagingHosts/\(Self.manifestName)")
    }

    public func isInstalled(_ target: ExtensionTarget) -> Bool { FileManager.default.fileExists(atPath: manifest(target).path) }

    /// The manifest as a browser reads it. The path must be absolute on macOS.
    func manifestData() throws -> Data {
        let body: [String: Any] = ["name": ExtensionHost.hostName, "description": "Rick browser bridge", "path": helper.path, "type": "stdio",
                                   "allowed_origins": ["chrome-extension://\(Self.extensionID)/"]]
        return try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys])
    }

    /// Writes the manifest for each installed browser and returns the ones written.
    @discardableResult
    public func install() throws -> [ExtensionTarget] {
        let data = try manifestData()
        let targets = ExtensionTarget.installed(in: applications)
        for target in targets {
            let file = manifest(target)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
        return targets
    }

    /// Removes only the manifest Rick wrote, from every browser it may be in.
    public func uninstall() throws {
        for target in ExtensionTarget.all where isInstalled(target) { try FileManager.default.removeItem(at: manifest(target)) }
    }
}
