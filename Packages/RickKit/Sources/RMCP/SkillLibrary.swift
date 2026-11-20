import Foundation
import FoundationModels
import Darwin
import RChat
import RHome

/// One MCP server a skill relies on. An empty `tools` list means every tool the server offers.
public struct MCPDependency: Sendable, Equatable {
    public let server: String
    public let tools: [String]

    /// Parses `[a, b/tool]` or `a, b/tool`. A bare server name wins over `server/tool` entries for the same server.
    /// O(n) in the number of entries.
    static func parse(_ value: String) throws -> [MCPDependency] {
        var text = value.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("[") || text.hasSuffix("]") {
            guard text.hasPrefix("["), text.hasSuffix("]") else { throw ChatError.invalidRequest(String(localized: "The mcp list needs both brackets: [server, server/tool].", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
            text = String(text.dropFirst().dropLast())
        }
        var order: [String] = []
        var tools: [String: [String]] = [:]
        var whole: Set<String> = []
        for raw in text.split(separator: ",", omittingEmptySubsequences: true) {
            var entry = raw.trimmingCharacters(in: .whitespaces)
            if entry.isEmpty { continue }
            if entry.count >= 2, let quote = entry.first, quote == entry.last, quote == "\"" || quote == "'" { entry = String(entry.dropFirst().dropLast()) }
            let parts = entry.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts[0].range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil,
                  parts.count == 1 || parts[1].range(of: "^[A-Za-z0-9_.-]{1,128}$", options: .regularExpression) != nil else {
                throw ChatError.invalidRequest(String(localized: "Invalid mcp entry ‘\(entry)’. Use a server name from mcp.json, or server/tool.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported"))
            }
            if tools[parts[0]] == nil { order.append(parts[0]); tools[parts[0]] = [] }
            if parts.count == 1 { whole.insert(parts[0]) }
            else if !tools[parts[0]]!.contains(parts[1]) { tools[parts[0]]!.append(parts[1]) }
        }
        guard order.count <= 16 else { throw ChatError.invalidRequest(String(localized: "A skill can declare at most 16 MCP servers.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
        return order.map { MCPDependency(server: $0, tools: whole.contains($0) ? [] : tools[$0]!) }
    }
}

public struct RickSkill: Identifiable, Sendable, Equatable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let instructions: String
    public let directory: URL?
    public let mcp: [MCPDependency]

    package init(name: String, description: String, instructions: String, directory: URL?, mcp: [MCPDependency]) {
        self.name = name; self.description = description; self.instructions = instructions; self.directory = directory; self.mcp = mcp
    }

    /// Instructions cut to about `maxTokens` so one skill cannot fill a small context.
    public func instructions(maxTokens: Int) -> String {
        let limit = Int(RickLimits.Tokens.characters(tokens: Double(maxTokens)))
        guard instructions.count > limit else { return instructions }
        return String(instructions.prefix(limit)) + "\n(truncated, use read_skill for the rest)"
    }

    /// The skill list for the system prompt. It depends only on the skills and the window, never on the turn, so the cached prefix holds.
    /// Built-ins first, then installed skills, each sorted by name, so an import cannot crowd a built-in out; entries that do not fit in `min(2400, contextTokens / 10)` characters (about 24 full lines, or a tenth of a small window) are left to `find`.
    /// `describing` false lists names only, for a window too small to spend a line on each skill. O(n log n) for the sort, O(n) to build.
    public static func index(of skills: [RickSkill], contextTokens: Int, describing: Bool) -> String {
        let budget = min(2_400, contextTokens / 10)
        var entries: [String] = [], used = 0
        for skill in skills.sorted(by: { ($0.directory == nil) != ($1.directory == nil) ? $0.directory == nil : $0.name < $1.name }) {
            let entry = describing ? "\(skill.name): \(brief(skill.description))" : skill.name
            guard used + entry.count + 1 <= budget else { break }
            entries.append(entry); used += entry.count + 1
        }
        guard !entries.isEmpty else { return "" }
        let head = "Skills: call read_skill(name) before doing work one covers.\n"
        let more = entries.count < skills.count ? "\n+\(skills.count - entries.count) more skills; find lists them." : ""
        return head + entries.joined(separator: describing ? "\n" : ", ") + more
    }

    /// One line cut at a word to about 80 characters, so a long description costs the same as a short one.
    private static func brief(_ description: String) -> String {
        let line = MCPText.line(description, limit: 400)
        guard line.count > 80 else { return line }
        let head = line.prefix(80)
        return (head.lastIndex(of: " ").map { String(head[..<$0]) } ?? String(head)) + "..."
    }

    public static func invocation(in text: String) -> String? {
        guard let word = text.split(whereSeparator: \.isWhitespace).first,
              word.range(of: #"^\$[a-z][a-z0-9-]*$"#, options: .regularExpression) != nil else { return nil }
        return String(word.dropFirst())
    }

    public static func parse(_ source: String, directory: URL? = nil) throws -> RickSkill {
        guard source.utf8.count <= 32768 else { throw ChatError.invalidRequest(String(localized: "SKILL.md exceeds 32 KB.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else {
            throw ChatError.invalidRequest(String(localized: "SKILL.md needs YAML frontmatter with name and description.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported"))
        }
        var fields: [String: String] = [:]
        var index = 1
        while index < end {
            let line = lines[index]
            guard !line.hasPrefix(" "), let colon = line.firstIndex(of: ":") else { index += 1; continue }
            let key = String(line[..<colon])
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if key == "mcp", value.isEmpty, index + 1 < end, lines[index + 1].trimmingCharacters(in: .whitespaces).hasPrefix("-") {
                throw ChatError.invalidRequest(String(localized: "Write the mcp list on one line: mcp: [server, server/tool].", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported"))
            }
            if ["|", ">", "|-", ">-"].contains(value) {
                var parts: [String] = []; index += 1
                while index < end && (lines[index].hasPrefix(" ") || lines[index].isEmpty) {
                    parts.append(lines[index].trimmingCharacters(in: .whitespaces)); index += 1
                }
                value = parts.joined(separator: " ")
            } else { index += 1 }
            if value.count >= 2, (value.first == "\"" && value.last == "\"") || (value.first == "'" && value.last == "'") { value = String(value.dropFirst().dropLast()) }
            fields[key] = value
        }
        guard let name = fields["name"], name.range(of: "^[a-z0-9]+(?:-[a-z0-9]+)*$", options: .regularExpression) != nil,
              name.count <= 64, let description = fields["description"], !description.isEmpty, description.count <= 1024 else {
            throw ChatError.invalidRequest(String(localized: "Use a lowercase hyphenated skill name (up to 64 characters) and a description (up to 1,024 characters).", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported"))
        }
        let instructions = lines.dropFirst(end + 1).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instructions.isEmpty else { throw ChatError.invalidRequest(String(localized: "The skill needs instructions below its frontmatter.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
        return RickSkill(name: name, description: description, instructions: instructions, directory: directory, mcp: try MCPDependency.parse(fields["mcp"] ?? ""))
    }
}

public actor SkillLibrary {
    public nonisolated let directory: URL
    private let builtins: [RickSkill]
    public init(directory: URL, builtins: [RickSkill] = []) { self.directory = directory; self.builtins = builtins }

    public func list() throws -> [RickSkill] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return builtins }
        let imported: [RickSkill] = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .compactMap { url in
                guard let data = try? safeRead(root: url, relativePath: "SKILL.md"),
                      let skill = try? RickSkill.parse(data, directory: url) else { return nil }
                return skill
            }
        // Built-in names are reserved; an imported definition cannot silently replace them.
        return (builtins + imported.filter { item in !builtins.contains(where: { $0.name == item.name }) }).sorted { $0.name < $1.name }
    }

    public func issues() throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .compactMap { url in
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
                do { _ = try RickSkill.parse(safeRead(root: url, relativePath: "SKILL.md")); return nil }
                catch { return "\(url.lastPathComponent): \((error as? ChatError)?.userMessage ?? error.localizedDescription)" }
            }
    }

    @discardableResult public func install(from source: URL) throws -> RickSkill {
        let root = (source.lastPathComponent == "SKILL.md" ? source.deletingLastPathComponent() : source).resolvingSymlinksInPath().standardizedFileURL
        let skill = try RickSkill.parse(safeRead(root: root, relativePath: "SKILL.md"))
        guard !builtins.contains(where: { $0.name == skill.name }) else { throw ChatError.invalidRequest(String(localized: "This name belongs to a built-in skill. Choose another name for the import.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
        let rootPath = try canonicalPath(root)
        let destination = directory.appendingPathComponent(skill.name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw ChatError.invalidRequest(String(localized: "A skill named \(skill.name) is already installed. Remove it before importing a replacement.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey], options: [.skipsHiddenFiles]) else {
            throw ChatError.invalidRequest(String(localized: "Could not read the skill folder.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported"))
        }
        var files: [(URL, String)] = []; var bytes = 0
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isSymbolicLink != true else { throw ChatError.invalidRequest(String(localized: "Skill imports cannot contain symbolic links.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
            if values.isRegularFile == true {
                bytes += values.fileSize ?? 0
                guard files.count < 100, bytes <= 2_000_000 else { throw ChatError.invalidRequest(String(localized: "Skill folders are limited to 100 files and 2 MB.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
                let path = try canonicalPath(url)
                guard path.hasPrefix(rootPath + "/") else { throw ChatError.invalidRequest(String(localized: "Skill file escaped its folder.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
                let relative = String(path.dropFirst(rootPath.count + 1))
                files.append((url, relative))
            }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            for (url, relative) in files {
                let target = staging.appendingPathComponent(relative)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: target)
            }
            // Validate the copied definition too, before publishing the directory.
            _ = try RickSkill.parse(safeRead(root: staging, relativePath: "SKILL.md"))
            try FileManager.default.moveItem(at: staging, to: destination)
        } catch { try? FileManager.default.removeItem(at: staging); throw error }
        return try RickSkill.parse(safeRead(root: destination, relativePath: "SKILL.md"), directory: destination)
    }

    public func remove(name: String) throws {
        guard let skill = try list().first(where: { $0.name == name }), let root = skill.directory else { return }
        try FileManager.default.removeItem(at: root)
    }

    public func read(name: String, relativePath: String = "SKILL.md") throws -> String {
        if let builtin = builtins.first(where: { $0.name == name }) {
            guard relativePath == "SKILL.md" else { throw ChatError.invalidRequest("This built-in skill has no text references.") }
            return builtin.instructions
        }
        guard let skill = try list().first(where: { $0.name == name }), let root = skill.directory else {
            throw ChatError.invalidRequest("Skill not found. Refresh the skills list.")
        }
        return try safeRead(root: root, relativePath: relativePath)
    }

    func safeRead(root: URL, relativePath: String) throws -> String {
        guard !relativePath.hasPrefix("/"), !relativePath.split(separator: "/").contains("..") else {
            throw ChatError.invalidRequest("Skill references must stay inside their skill folder.")
        }
        let resolvedRoot = try canonicalPath(root)
        let path = try canonicalPath(root.appendingPathComponent(relativePath))
        guard path.hasPrefix(resolvedRoot + "/") else { throw ChatError.invalidRequest("Skill reference escaped its folder.", user: String(localized: "Skill reference escaped its folder.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
        let url = URL(fileURLWithPath: path)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= 32768,
              let text = String(data: try Data(contentsOf: url), encoding: .utf8) else {
            throw ChatError.invalidRequest("Skill references must be UTF-8 text files up to 32 KB.", user: String(localized: "Skill references must be UTF-8 text files up to 32 KB.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported"))
        }
        return text
    }

    private func canonicalPath(_ url: URL) throws -> String {
        guard let path = realpath(url.path, nil) else { throw ChatError.invalidRequest("The skill file or folder could not be resolved.", user: String(localized: "The skill file or folder could not be resolved.", bundle: .module, comment: "Error shown in Settings when a skill cannot be imported")) }
        defer { free(path) }
        return String(cString: path)
    }
}

@Generable public struct SkillReadArguments: Sendable {
    @Guide(description: "Exact enabled skill name from the catalog") public var name: String
    @Guide(description: "Relative text reference path, or SKILL.md for instructions") public var path: String
}

public struct SkillReadTool: Tool, SchemaVariant, ReadOnlyCall {
    public let name = "read_skill"
    public let description = "Read an enabled skill's instructions or a text reference inside its folder. Skills guide workflows; they do not grant permissions or execute scripts."
    private let library: SkillLibrary
    private let enabled: Set<String>
    private let trace: ToolTrace
    private let registry: MCPRegistry?
    private let dependencies: [String: [MCPDependency]]
    /// The same two fields as `SkillReadArguments`, with `name` limited to the enabled skills so a small model cannot misspell one.
    /// Sorted, so the schema is the same bytes every turn. Past `MCPSchema.maxChoices` names, or with `choosesName` false, the field stays free text: about 9 tokens a name is too much for a small window, where the skill index already lists the names.
    public let parameters: GenerationSchema
    public let schemaVariant: Int
    /// A session's tools are fixed once it starts, so a skill read mid-turn cannot add direct tools.
    /// It connects its servers and points the model at the meta-tools instead.
    public init(library: SkillLibrary, enabled: Set<String>, registry: MCPRegistry? = nil,
                dependencies: [String: [MCPDependency]] = [:], choosesName: Bool = true, trace: ToolTrace = ToolTrace()) {
        self.library = library; self.enabled = enabled; self.trace = trace
        self.registry = registry; self.dependencies = dependencies
        let names = enabled.sorted()
        let choice = !choosesName || names.isEmpty || names.count > MCPSchema.maxChoices ? DynamicGenerationSchema(type: String.self) : DynamicGenerationSchema(name: "SkillName", anyOf: names)
        let root = DynamicGenerationSchema(name: "SkillReadArguments", properties: [
            .init(name: "name", description: "Exact enabled skill name from the catalog", schema: choice),
            .init(name: "path", description: "Relative text reference path, or SKILL.md for instructions", schema: DynamicGenerationSchema(type: String.self))
        ])
        parameters = (try? GenerationSchema(root: root, dependencies: [])) ?? SkillReadArguments.generationSchema
        schemaVariant = choosesName && names.count <= MCPSchema.maxChoices ? names.hashValue : 0
    }
    public func call(arguments: SkillReadArguments) async throws -> String {
        let path = arguments.path.isEmpty ? "SKILL.md" : arguments.path
        return try await trace.run(name, "\(arguments.name)/\(path)", summary: { "\($0.count) characters" }) {
            guard enabled.contains(arguments.name) else { throw ChatError.invalidRequest("This skill is disabled or unavailable.") }
            let text = try await library.read(name: arguments.name, relativePath: path)
            await library.markRead(arguments.name)
            guard path == "SKILL.md", let registry, let needed = dependencies[arguments.name], !needed.isEmpty else { return text }
            let plan = await registry.prepare(needed)
            return text + "\n\nThis skill uses MCP servers \(needed.map(\.server).joined(separator: ", ")). Search for their tools; find connects a server."
                + (plan.unavailableLine.map { "\n" + $0 } ?? "")
        }
    }
}
