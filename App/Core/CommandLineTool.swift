import Foundation
import RHome

/// The `rick` command ships inside the app. Only after the person says yes, in setup or Settings, it is linked into a folder that needs no administrator rights and that folder is put on the login shell's PATH.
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

    /// Whether `folder/rick` links to this copy's helper.
    static func isInstalled(helper: URL = helper, in folder: URL = defaultFolder) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("rick").path)) == helper.path
    }

    static let profileMarker = "# rick cli"
    static let pathLine = #"case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac"#
    /// Where `enable` last wrote the block, so turning it off finds a profile that only a login shell's ZDOTDIR names.
    private static let profileKey = "cliProfilePath"

    /// The profile's text, or "" when there is no file. A file that exists but cannot be read throws, so it is never taken for empty and replaced.
    private static func text(of profile: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: profile.path) else { return "" }
        do { return try String(contentsOf: profile, encoding: .utf8) }
        catch { throw Failure(errorDescription: "Could not read \(profile.path), so it was left alone.") }
    }

    /// Replaces the profile's whole text through a synced temporary file beside it, so a full disk or a crash leaves the original whole, with its permissions.
    /// A link is written through to its target and stays a link. A read-only profile is refused: renaming over it would ignore the person's setting.
    private static func write(_ text: String, to profile: URL) throws {
        let manager = FileManager.default, target = profile.resolvingSymlinksInPath()
        guard manager.fileExists(atPath: target.path) else {
            // A link to a missing file, such as a dotfiles folder that is not there, would be replaced by a new plain file.
            guard (try? manager.destinationOfSymbolicLink(atPath: profile.path)) == nil else { throw CocoaError(.fileWriteUnknown) }
            return try Data(text.utf8).write(to: target, options: .atomic)
        }
        guard manager.isWritableFile(atPath: target.path) else { throw CocoaError(.fileWriteNoPermission) }
        let mode = try manager.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int ?? 0o644
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).rick-\(UUID().uuidString)")
        do {
            try Data().write(to: temporary, options: .withoutOverwriting)
            try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: temporary.path)
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            try handle.write(contentsOf: Data(text.utf8))
            try handle.synchronize()
            guard try manager.replaceItemAt(target, withItemAt: temporary) != nil else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }

    /// Appends one guarded PATH block to a login profile unless the marker is already there. Other lines are never touched.
    static func addPathBlock(to profile: URL) throws {
        let existing = try text(of: profile)
        guard !existing.contains(profileMarker) else { return }
        let gap = existing.isEmpty || existing.hasSuffix("\n\n") ? "" : existing.hasSuffix("\n") ? "\n" : "\n\n"
        let block = gap + profileMarker + "\n" + pathLine + "\n"
        do { try write(existing + block, to: profile) }
        catch { throw Failure(errorDescription: "Could not add a line to \(profile.path). Check that you can write to it.") }
    }

    /// Takes out the marker line and, when it follows unchanged, the PATH line Rick wrote. Every other line, blank ones included, stays as it was.
    /// A profile that is a link to a dotfiles folder stays a link. A file without the marker is not written at all. O(lines).
    static func removePathBlock(from profile: URL) throws {
        let existing = try text(of: profile)
        guard existing.contains(profileMarker) else { return }
        var lines = existing.components(separatedBy: "\n")
        while let marker = lines.firstIndex(of: profileMarker) {
            let end = lines.index(after: marker) < lines.endIndex && lines[lines.index(after: marker)] == pathLine ? marker + 2 : marker + 1
            lines.removeSubrange(marker..<end)
        }
        do { try write(lines.joined(separator: "\n"), to: profile) }
        catch { throw Failure(errorDescription: "Could not remove Rick's line from \(profile.path). Check that you can write to it.") }
    }

    /// The person's yes: links the command, then adds the PATH block to the profile a login zsh reads, unless that shell already finds the folder or a block is already in place.
    /// Runs a login shell once, for a few seconds at most, so call it off the main thread.
    static func enable(folder: URL = defaultFolder) throws {
        try install(into: folder)
        guard !profiles().contains(where: { ((try? text(of: $0)) ?? "").contains(profileMarker) }) else { return }
        guard let shell = loginShell() else {
            throw Failure(errorDescription: "The rick command is in \(folder.path), but your login shell did not answer, so it is not on your PATH yet. Add that folder to your PATH, or turn this off and on again.")
        }
        guard !shell.entries.contains(folder.path) else { return }
        let profile = (shell.zdotdir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser : URL(fileURLWithPath: shell.zdotdir)).appendingPathComponent(".zprofile")
        try addPathBlock(to: profile)
        UserDefaults.standard.set(profile.path, forKey: profileKey)
    }

    /// The person's no after a yes: removes a link to any copy of Rick's helper and the PATH block from every profile it may be in. A file named rick that is not such a link stays.
    static func disable(folder: URL = defaultFolder) throws {
        let link = folder.appendingPathComponent("rick")
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.hasSuffix("/Contents/Helpers/rick") {
            try FileManager.default.removeItem(at: link)
        }
        for profile in profiles() { try removePathBlock(from: profile) }
        UserDefaults.standard.removeObject(forKey: profileKey)
    }

    /// The profiles the block may be in: the one `enable` recorded, ~/.zprofile, and the one under this process's ZDOTDIR. Builds before the recorded path wrote there too.
    private static func profiles() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let zdotdir = ProcessInfo.processInfo.environment["ZDOTDIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } ?? home
        let paths = [UserDefaults.standard.string(forKey: profileKey)].compactMap { $0 } + [home, zdotdir].map { $0.appendingPathComponent(".zprofile").path }
        return Array(Set(paths)).sorted().map { URL(fileURLWithPath: $0) }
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

extension RickCore {
    /// The person's answer about the `rick` command, remembered first so a launch follows it even if applying it fails. Applying may run a login shell, so it runs off the main actor.
    func setCommandLineTool(_ on: Bool) async throws {
        try settingsFile.update { $0.commandLineTool = on }
        try await Task.detached { if on { try CommandLineTool.enable() } else { try CommandLineTool.disable() } }.value
    }
}
