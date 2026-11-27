import CryptoKit
import Foundation
import RChat
import RToolsCore

/// Chrome for Testing, Google's own build for automation, fetched once when no supported browser is installed and a person agrees.
/// Google signs it only ad hoc, so the check is the MD5 its storage lists for the file: it catches a damaged or swapped download, and is not proof of who built it.
struct ChromeForTesting: Sendable {
    struct Release: Equatable, Sendable {
        var version: String, url: URL, size: Int64, md5: String
    }

    static let appName = "Google Chrome for Testing"
    static let displayName = "Chrome for Testing"
    private static let index = URL(string: "https://googlechromelabs.github.io/chrome-for-testing/last-known-good-versions-with-downloads.json")!
    private static let bucket = "chrome-for-testing-public"

    #if arch(arm64)
    var platform = "mac-arm64"
    #else
    var platform = "mac-x64"
    #endif
    var get: @Sendable (URL) async throws -> Data = { url in
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
    /// Saves the file at the address to the destination without holding it in memory.
    var download: @Sendable (URL, URL) async throws -> Void = { url, destination in
        let session = URLSession(configuration: { let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 60; c.timeoutIntervalForResource = 3600; return c }())
        let (file, response) = try await session.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        try FileManager.default.moveItem(at: file, to: destination)
    }
    var unzip: @Sendable (URL, URL) async throws -> Bool = { zip, destination in
        try await LiveProcessRunner().run(ProcessSpec("/usr/bin/ditto", ["-x", "-k", zip.path, destination.path], timeout: .seconds(600))).status == 0
    }

    /// The stable release for this Mac with the size and MD5 Google's storage lists for it.
    func latest() async throws -> Release {
        struct Index: Decodable {
            struct Download: Decodable { var platform: String, url: String }
            struct Channel: Decodable { var version: String, downloads: [String: [Download]] }
            var channels: [String: Channel]
        }
        struct Object: Decodable { var size: String, md5Hash: String }
        let prefix = "https://storage.googleapis.com/\(Self.bucket)/"
        let stable = try JSONDecoder().decode(Index.self, from: await get(Self.index)).channels["Stable"]
        guard let stable, let found = stable.downloads["chrome"]?.first(where: { $0.platform == platform }), found.url.hasPrefix(prefix), let url = URL(string: found.url) else {
            throw ChatError.unavailable("Google's list of Chrome for Testing downloads has none for this Mac.")
        }
        let name = String(found.url.dropFirst(prefix.count)).addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? ""
        let object = try JSONDecoder().decode(Object.self, from: await get(URL(string: "https://storage.googleapis.com/storage/v1/b/\(Self.bucket)/o/\(name)")!))
        guard let size = Int64(object.size), size > 0, !object.md5Hash.isEmpty else { throw ChatError.unavailable("Google's storage did not list a checksum for the download, so Rick will not fetch it.") }
        return Release(version: stable.version, url: url, size: size, md5: object.md5Hash)
    }

    static func card(_ release: Release) -> String {
        "No supported browser is installed. Download \(displayName) \(release.version) (\(ByteCountFormatter.string(fromByteCount: release.size, countStyle: .file))) from storage.googleapis.com, Google's own build for automation?\n"
            + "Rick keeps it in ~/.rick/browser/chromium and uses it only for its own browser. Your own browsers and logins are not touched, and it starts with no logins.\n"
            + "Google signs it only ad hoc, so Rick checks the file against the checksum Google lists. Nothing is downloaded until you allow this."
    }

    /// Asks `agree` with the card, then downloads, checks and unpacks into `folder/chromium`. O(size) time, constant memory.
    func install(into folder: URL, agree: (String) async throws -> Void) async throws -> BrowserInstall {
        let release: Release
        do { release = try await latest() } catch let error as ChatError { throw error } catch {
            throw ChatError.unavailable("Rick could not reach Google to look up a browser to download (\(error.localizedDescription)). Check the connection, or ask the user to install Google Chrome from google.com/chrome.")
        }
        try await agree(Self.card(release))
        let files = FileManager.default
        try RealProfileCopy.secureFolder(folder)
        let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        guard free.map({ $0 > release.size * 4 }) ?? true else { throw ChatError.unavailable("There is not enough free disk space to download and unpack the browser. Free some space, then try again.") }
        let stage = folder.appending(path: ".fetching-" + UUID().uuidString)
        defer { try? files.removeItem(at: stage) }
        try files.createDirectory(at: stage, withIntermediateDirectories: true)
        let zip = stage.appending(path: "chrome.zip"), unpacked = stage.appending(path: "unpacked")
        do { try await download(release.url, zip) } catch {
            throw ChatError.unavailable("The browser download failed (\(error.localizedDescription)). Nothing was installed. Try again, or ask the user to install Google Chrome from google.com/chrome.")
        }
        guard try Self.md5(of: zip) == release.md5 else { throw ChatError.unavailable("The downloaded browser did not match the checksum Google lists, so Rick deleted it.") }
        guard try await unzip(zip, unpacked) else { throw ChatError.unavailable("The downloaded browser could not be unpacked.") }
        let app = unpacked.appending(path: "chrome-\(platform)/\(Self.appName).app")
        let target = folder.appending(path: "chromium")
        try? files.removeItem(at: target)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        try files.moveItem(at: app, to: target.appending(path: app.lastPathComponent))
        guard let installed = BrowserLocator.downloaded(in: folder) else { throw ChatError.unavailable("The downloaded browser did not contain a program Rick can start.") }
        return installed
    }

    static func md5(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return Data(hash.finalize()).base64EncodedString()
    }
}
