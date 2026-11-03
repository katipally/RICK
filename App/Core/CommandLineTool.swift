import Foundation
import RHome

/// The `rick` command ships inside the app. Every launch links it into a folder that needs no administrator rights and puts that folder on the login shell's PATH.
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
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == helper.path, FileManager.default.fileExists(atPath: link.path) { return link }
        if let kind = try? FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType {
            guard kind == .typeSymbolicLink else { throw Failure(errorDescription: "\(link.path) already exists and is not a link, so it was left alone.") }
            try FileManager.default.removeItem(at: link)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
        return link
    }

    static let profileMarker = "# rick cli"

    /// Appends one guarded PATH block to a login profile unless the marker is already there. Other lines are never touched.
    static func addPathBlock(to profile: URL) throws {
        let existing = (try? String(contentsOf: profile, encoding: .utf8)) ?? ""
        guard !existing.contains(profileMarker) else { return }
        let gap = existing.isEmpty || existing.hasSuffix("\n\n") ? "" : existing.hasSuffix("\n") ? "\n" : "\n\n"
        let block = gap + profileMarker + "\n" + #"case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac"# + "\n"
        if existing.isEmpty { FileManager.default.createFile(atPath: profile.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: profile)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(block.utf8))
    }

    /// Links the command, then makes sure a new terminal finds it: ~/.local/bin is not on a stock macOS PATH.
    /// Blocks on a login shell for a few seconds at most, so call it off the main thread.
    static func installAndExposeOnPath(folder: URL = defaultFolder) {
        do { try install(into: folder) } catch { RickLog.error("Could not link the rick command: \(error.localizedDescription)"); return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let processZdotdir = ProcessInfo.processInfo.environment["ZDOTDIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } ?? home
        let known = [home, processZdotdir].map { $0.appendingPathComponent(".zprofile") }
        guard !known.contains(where: { ((try? String(contentsOf: $0, encoding: .utf8)) ?? "").contains(profileMarker) }), let shell = loginShell() else { return }
        guard !shell.entries.contains(folder.path) else { return }
        let profile = (shell.zdotdir.isEmpty ? home : URL(fileURLWithPath: shell.zdotdir)).appendingPathComponent(".zprofile")
        do { try addPathBlock(to: profile) } catch { RickLog.error("Could not add \(folder.path) to \(profile.path): \(error.localizedDescription)") }
    }

    /// ZDOTDIR and PATH as a login zsh sees them (ZDOTDIR is usually set in .zshenv, which this app never reads), or nil if zsh does not answer in time.
    private static func loginShell() -> (zdotdir: String, entries: [String])? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-l", "-c", #"print -r -- "$ZDOTDIR"; print -r -- "$PATH""#]
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if process.isRunning { process.terminate() } }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        guard process.terminationStatus == 0, lines.count >= 3 else { return nil }
        return (String(lines[lines.count - 3]), lines[lines.count - 2].split(separator: ":").map(String.init))
    }
}
