import Foundation

/// The `rick` command ships inside the app. Installing it links it into a folder on the user's PATH, which needs no administrator rights.
enum CommandLineTool {
    static var helper: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rick") }
    static var defaultFolder: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true) }

    struct Failure: LocalizedError { let errorDescription: String? }

    /// Links `folder/rick` to `helper`, replacing only an earlier link. A real file of that name is the user's and stays.
    @discardableResult
    static func install(helper: URL = helper, into folder: URL = defaultFolder) throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure(errorDescription: "This copy of Rick has no command line tool inside it.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = folder.appendingPathComponent("rick")
        if let kind = try? FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType {
            guard kind == .typeSymbolicLink else { throw Failure(errorDescription: "\(link.path) already exists and is not a link, so it was left alone.") }
            try FileManager.default.removeItem(at: link)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
        return link
    }
}
