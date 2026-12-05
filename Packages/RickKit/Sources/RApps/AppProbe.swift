import Foundation
import os
import RCore
import RTools
import Security

/// The channels an app offers, from its Info.plist and folder layout only. Cheap enough to call per app in a list.
public struct AppChannels: Sendable, Equatable {
    public var scriptable: Bool
    public var urlSchemes: [String]
    /// Executables inside the bundle other than the app's main one.
    public var bundledCLIs: [URL]
    /// Symlinks on PATH that resolve into the bundle.
    public var pathLinks: [String]
    public init(scriptable: Bool = false, urlSchemes: [String] = [], bundledCLIs: [URL] = [], pathLinks: [String] = []) {
        self.scriptable = scriptable; self.urlSchemes = urlSchemes; self.bundledCLIs = bundledCLIs; self.pathLinks = pathLinks
    }
    public var canGenerate: Bool { scriptable || !urlSchemes.isEmpty || !bundledCLIs.isEmpty || !pathLinks.isEmpty }
}

public struct SdefSuite: Sendable, Equatable {
    public struct Param: Sendable, Equatable { public var name: String, type: String, optional: Bool }
    public struct Command: Sendable, Equatable {
        public var name: String, summary = "", direct: Param? = nil, params: [Param] = [], result = ""
    }
    public struct Property: Sendable, Equatable { public var name: String, type: String, writable: Bool }
    public struct Class: Sendable, Equatable {
        public var name: String, inherits = "", summary = "", plural = ""
        public var properties: [Property] = [], elements: [String] = [], responds: [String] = []
    }
    public struct Enumeration: Sendable, Equatable { public var name: String, values: [String] = [] }
    public var name: String, summary = ""
    public var commands: [Command] = [], classes: [Class] = [], enumerations: [Enumeration] = []
    static let standard: Set<String> = ["standard suite", "text suite", "type names suite", "required suite", "core suite"]
    public var isStandard: Bool { Self.standard.contains(name.lowercased()) }
}

extension ScriptTerms {
    /// The terms of a probed dictionary: commands and their parameters as verbs; classes, properties, elements and enumerators as nouns.
    public init(suites: [SdefSuite]) {
        var nouns: [String] = [], verbs: [String] = []
        for suite in suites {
            for c in suite.classes { nouns += [c.name, c.plural] + c.properties.map(\.name) + c.elements }
            for e in suite.enumerations { nouns += [e.name] + e.values }
            for c in suite.commands { verbs += [c.name] + c.params.map(\.name) }
        }
        self.init(nouns: nouns.filter { !$0.isEmpty }, verbs: verbs)
    }
}

public struct BundledCLI: Sendable, Equatable {
    public var path: String
    /// `--help` output, clipped. Nil for helpers in Contents/MacOS, which are never run.
    public var help: String?
}

public struct ProbeReport: Sendable {
    public var bundleID: String, appName: String, appVersion: String
    public var channels: AppChannels
    public var suites: [SdefSuite]
    public var clis: [BundledCLI]

    /// The scripting dictionary as compact text of at most `budget` characters (default about 7k tokens), and whether anything was cut.
    /// The app's own suites come before Standard/Text suites. Three detail levels are tried in turn (descriptions, then types, then bare names)
    /// and the first that fits wins; if even bare names do not fit, suites are added in priority order and the last one is cut at a line.
    /// O(size of the dictionary): each suite is rendered at most three times, plus an O(s log s) sort of suites.
    public func dictionary(budget: Int = AppProbe.dictionaryBudget) -> (text: String, truncated: Bool) {
        let ordered = suites.enumerated().sorted { ($0.element.isStandard ? 1 : 0, $0.offset) < ($1.element.isStandard ? 1 : 0, $1.offset) }.map(\.element)
        for level in [2, 1] {
            let parts = ordered.map { SdefRender.suite($0, level: level) }
            if parts.reduce(0, { $0 + $1.count + 1 }) <= budget { return (parts.joined(separator: "\n"), false) }
        }
        var out = "", used = 0, cut = false
        for part in ordered.map({ SdefRender.suite($0, level: 0) }) {
            if used + part.count + 1 <= budget { out += part + "\n"; used += part.count + 1; continue }
            cut = true
            for line in part.split(separator: "\n", omittingEmptySubsequences: false) where used + line.count + 1 <= budget { out += line + "\n"; used += line.count + 1 }
            break
        }
        return (out, cut)
    }
}

public struct AppProbe: Sendable {
    public static let dictionaryBudget = 24_000
    static let helpBudget = 2_500, helpTimeout = Duration.seconds(3), maxHelpCLIs = 6
    static let binFolders = ["Contents/Resources/app/bin", "Contents/SharedSupport/bin", "Contents/Resources/bin"]
    /// Where an app's installer usually links its CLI. Searched for bare executable names too.
    public static var defaultSearchDirs: [String] {
        LoginShellPath.directories
    }

    private static let recent = OSAllocatedUnfairLock<(made: Date, probe: AppProbe)?>(initialState: nil)

    /// A shared probe younger than `ttl` seconds, so repeated discovers do not rescan PATH for symlinks each time.
    public static func cached(ttl: TimeInterval = 60) -> AppProbe {
        recent.withLock { held in
            if let held, Date().timeIntervalSince(held.made) < ttl { return held.probe }
            let probe = AppProbe()
            held = (Date(), probe)
            return probe
        }
    }

    /// The Team ID a Mach-O or bundle is signed with, or nil when unsigned, ad hoc or an Apple platform binary. `validate` also checks the signature is intact.
    public static func teamID(of url: URL, validate: Bool) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        if validate, SecStaticCodeCheckValidity(code, [], nil) != errSecSuccess { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    let process: any ProcessRunning
    /// Team ID of a code file; the second argument asks for the signature to be checked. A seam for tests.
    var teamID: @Sendable (URL, Bool) -> String? = { AppProbe.teamID(of: $0, validate: $1) }
    let searchDirs: [String]
    /// Every symlink in the search dirs that points somewhere: (link path, resolved target). Read once, so listing many apps stays cheap.
    let links: [(link: String, target: String)]

    public init(process: any ProcessRunning = LiveProcessRunner(), searchDirs: [String] = AppProbe.defaultSearchDirs) {
        self.process = process
        self.searchDirs = searchDirs
        var seen = Set<String>()
        links = searchDirs.filter { seen.insert($0).inserted }.flatMap { dir in
            ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).compactMap { name in
                let path = dir + "/" + name
                guard (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil else { return nil }
                return (path, URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
            }
        }
    }

    public static func info(of appURL: URL) -> (bundleID: String, name: String, version: String)? {
        guard let plist = plist(appURL), let id = plist["CFBundleIdentifier"] as? String else { return nil }
        let name = (plist["CFBundleDisplayName"] as? String) ?? (plist["CFBundleName"] as? String) ?? appURL.deletingPathExtension().lastPathComponent
        return (id, name, (plist["CFBundleShortVersionString"] as? String) ?? "")
    }

    static func plist(_ appURL: URL) -> [String: Any]? {
        NSDictionary(contentsOf: appURL.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
    }

    public static func urlSchemes(of appURL: URL) -> [String] {
        let types = plist(appURL)?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        return Array(Set(types.flatMap { ($0["CFBundleURLSchemes"] as? [String] ?? []).map { $0.lowercased() } })).sorted()
    }

    /// `executable` as a real file inside `bundle`: an absolute path, or a bare name found in `searchDirs`. Symlinks are followed first, so a link out of the bundle fails.
    public static func resolveCLI(_ executable: String, bundle: URL, searchDirs: [String] = defaultSearchDirs) -> URL? {
        let root = bundle.resolvingSymlinksInPath().path + "/"
        let candidates = executable.hasPrefix("/") ? [executable] : executable.contains("/") ? [] : searchDirs.map { $0 + "/" + executable }
        for candidate in candidates {
            let resolved = URL(fileURLWithPath: candidate).resolvingSymlinksInPath()
            var directory: ObjCBool = false
            if resolved.path.hasPrefix(root), FileManager.default.isExecutableFile(atPath: resolved.path),
               FileManager.default.fileExists(atPath: resolved.path, isDirectory: &directory), !directory.boolValue { return resolved }
        }
        return nil
    }

    public func channels(of appURL: URL) -> AppChannels {
        let plist = Self.plist(appURL) ?? [:]
        let flag = plist["NSAppleScriptEnabled"]
        let scriptable = (flag as? Bool) == true || (flag as? String)?.lowercased() == "yes" || plist["OSAScriptingDefinition"] != nil
        let root = appURL.resolvingSymlinksInPath().path + "/"
        let main = plist["CFBundleExecutable"] as? String
        let clis = Self.binFolders.flatMap { Self.executables(in: appURL.appendingPathComponent($0), root: root) }
            + Self.executables(in: appURL.appendingPathComponent("Contents/MacOS"), root: root).filter { $0.lastPathComponent != main }
        return AppChannels(scriptable: scriptable, urlSchemes: Self.urlSchemes(of: appURL), bundledCLIs: Array(clis.prefix(40)),
                           pathLinks: links.filter { $0.target.hasPrefix(root) }.map(\.link).sorted())
    }

    private static func executables(in dir: URL, root: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .map { $0.resolvingSymlinksInPath() }
            .filter { url in
                var isDirectory: ObjCBool = false
                return url.path.hasPrefix(root) && FileManager.default.isExecutableFile(atPath: url.path) && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
            }
            .sorted { $0.path < $1.path }
    }

    /// Reads the dictionary and runs `--help` on bundled CLIs. Cancellable; each child runs in its own process group with a timeout.
    public func probe(_ appURL: URL) async throws -> ProbeReport {
        try Task.checkCancellation()
        guard let info = Self.info(of: appURL) else { throw AppsError.invalidMap("\(appURL.lastPathComponent) has no bundle identifier.") }
        let channels = channels(of: appURL)
        var suites: [SdefSuite] = []
        if channels.scriptable {
            let result = try await process.run(ProcessSpec("/usr/bin/sdef", [appURL.path], timeout: .seconds(20), maxBytes: SdefParser.maxBytes))
            let base = (Self.plist(appURL)?["OSAScriptingDefinition"] as? String).map { appURL.appendingPathComponent("Contents/Resources/" + $0) }
            if result.status == 0 { suites = SdefParser.parse(result.output, base: base) }
        }
        let root = appURL.resolvingSymlinksInPath().path + "/"
        // --help runs code, so only code signed by the app's own team runs, with no inherited environment and nothing to find in the working directory.
        let team = teamID(appURL, false)
        let helpable = Array(channels.bundledCLIs.filter { !$0.path.contains("/Contents/MacOS/") && team != nil && teamID($0, true) == team }.prefix(Self.maxHelpCLIs))
        var helps: [String: String] = [:]
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("rick-help-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LANG": "C"]
        try await withThrowingTaskGroup(of: (String, String?).self) { group in
            for url in helpable where url.path.hasPrefix(root) {
                group.addTask {
                    let result = try await process.run(ProcessSpec(url.path, ["--help"], directory: scratch, environment: environment, timeout: Self.helpTimeout, maxBytes: 16_000))
                    return (url.path, result.timedOut ? nil : result.output.trimmingCharacters(in: .whitespacesAndNewlines).clipped(Self.helpBudget))
                }
            }
            for try await (path, help) in group { if let help, !help.isEmpty { helps[path] = help } }
        }
        let all = channels.bundledCLIs.map { BundledCLI(path: $0.path, help: helps[$0.path]) }
        return ProbeReport(bundleID: info.bundleID, appName: info.name, appVersion: info.version, channels: channels, suites: suites, clis: all)
    }
}

enum SdefRender {
    static func suite(_ s: SdefSuite, level: Int) -> String {
        let note = { (text: String) in level == 2 && !text.isEmpty ? " - " + text.oneLine.clipped(70) : "" }
        func param(_ p: SdefSuite.Param) -> String { level == 0 ? p.name : "\(p.name): \(p.type)" + (p.optional ? "?" : "") }
        var lines = ["suite \(s.name)\(note(s.summary))"]
        for c in s.commands {
            let direct = c.direct.map { "<\(level == 0 ? "direct" : $0.type)\($0.optional ? "?" : "")>" } ?? ""
            let result = level == 0 || c.result.isEmpty ? "" : " -> \(c.result)"
            lines.append(" cmd \(c.name) \(direct)(\(c.params.map(param).joined(separator: ", ")))\(result)\(note(c.summary))")
        }
        for c in s.classes {
            let props = c.properties.map { level == 0 ? $0.name : "\($0.name): \($0.type)\($0.writable ? "" : " ro")" }
            var line = " class \(c.name)" + (c.inherits.isEmpty ? "" : " : \(c.inherits)")
            if !props.isEmpty { line += " props[\(props.joined(separator: ", "))]" }
            if !c.elements.isEmpty { line += " has[\(c.elements.joined(separator: ", "))]" }
            if level > 0, !c.responds.isEmpty { line += " responds[\(c.responds.joined(separator: ", "))]" }
            lines.append(line + note(c.summary))
        }
        for e in s.enumerations { lines.append(" enum \(e.name): " + e.values.prefix(level == 0 ? 6 : 24).joined(separator: " | ")) }
        return lines.joined(separator: "\n")
    }
}

/// Reads sdef XML into suites. Tolerates truncated input: whatever parsed before the break is kept. O(length of the xml).
final class SdefParser: NSObject, XMLParserDelegate {
    static let maxBytes = 8_000_000
    private var suites: [SdefSuite] = []
    /// Each `xi:include` href, with the commands its xpointer leaves out (`not(self::command and @name = 'save')`): the app defines its own or has none.
    private var includes: [(href: String, without: Set<String>)] = []
    private enum Target { case direct, param, result, property, element, none }
    private var target = Target.none
    private var skip = 0
    private var inClass = false, inEnum = false

    /// The suites of `xml` and of every local file it pulls in with `xi:include`. Apple's apps take make, delete, move, duplicate and the other standard verbs from
    /// CocoaStandard.sdef that way, and `/usr/bin/sdef` leaves the include unresolved. `base` is where a relative include starts. Each file is read once, so a cycle ends.
    /// O(total length of the xml read).
    static func parse(_ xml: String, base: URL? = nil) -> [SdefSuite] {
        var seen = Set<String>()
        return parse(xml, base: base, seen: &seen)
    }

    private static func parse(_ xml: String, base: URL?, seen: inout Set<String>) -> [SdefSuite] {
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldResolveExternalEntities = false
        let delegate = SdefParser()
        parser.delegate = delegate
        parser.parse()
        var suites = delegate.suites.filter { !$0.commands.isEmpty || !$0.classes.isEmpty || !$0.enumerations.isEmpty }
        for (href, without) in delegate.includes {
            guard let url = URL(string: href, relativeTo: base), url.isFileURL else { continue }
            let path = url.standardizedFileURL.path
            guard seen.insert(path).inserted, let data = FileManager.default.contents(atPath: path), data.count <= maxBytes else { continue }
            suites += parse(String(decoding: data, as: UTF8.self), base: url, seen: &seen).map { suite in
                var suite = suite
                suite.commands.removeAll { without.contains($0.name) }
                return suite
            }
        }
        return suites
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        if skip > 0 || a["hidden"] == "yes" { skip += 1; return }
        let type = a["type"] ?? "", optional = a["optional"] == "yes"
        let n = suites.count - 1
        switch name {
        case "suite": suites.append(SdefSuite(name: a["name"] ?? "", summary: a["description"] ?? ""))
        case "command", "event":
            guard n >= 0 else { return }
            suites[n].commands.append(.init(name: a["name"] ?? "", summary: a["description"] ?? "")); inClass = false; inEnum = false; target = .none
        case "direct-parameter":
            guard n >= 0, !suites[n].commands.isEmpty else { return }
            suites[n].commands[suites[n].commands.count - 1].direct = .init(name: "direct", type: type, optional: optional); target = .direct
        case "parameter":
            guard n >= 0, !suites[n].commands.isEmpty else { return }
            suites[n].commands[suites[n].commands.count - 1].params.append(.init(name: a["name"] ?? "", type: type, optional: optional)); target = .param
        case "result":
            guard n >= 0, !suites[n].commands.isEmpty else { return }
            suites[n].commands[suites[n].commands.count - 1].result = type; target = .result
        case "class", "class-extension", "record-type":
            guard n >= 0 else { return }
            suites[n].classes.append(.init(name: a["name"] ?? a["extends"] ?? "", inherits: a["inherits"] ?? "", summary: a["description"] ?? "", plural: a["plural"] ?? "")); inClass = true; target = .none
        case "property":
            guard n >= 0, inClass, !suites[n].classes.isEmpty else { return }
            suites[n].classes[suites[n].classes.count - 1].properties.append(.init(name: a["name"] ?? "", type: type, writable: a["access"] != "r")); target = .property
        case "element":
            guard n >= 0, inClass, !suites[n].classes.isEmpty else { return }
            suites[n].classes[suites[n].classes.count - 1].elements.append(type); target = .element
        case "responds-to":
            guard n >= 0, inClass, !suites[n].classes.isEmpty, let command = a["command"] ?? a["name"] else { return }
            suites[n].classes[suites[n].classes.count - 1].responds.append(command)
        case "enumeration":
            guard n >= 0 else { return }
            suites[n].enumerations.append(.init(name: a["name"] ?? "")); inEnum = true; inClass = false
        case "enumerator":
            guard n >= 0, inEnum, !suites[n].enumerations.isEmpty else { return }
            suites[n].enumerations[suites[n].enumerations.count - 1].values.append(a["name"] ?? "")
        case "type": addChildType(a["type"] ?? "", list: a["list"] == "yes")
        case "xi:include":
            guard let href = a["href"] else { break }
            let pointer = a["xpointer"] ?? ""
            let without = pointer.contains("not(self::command") ? Set(pointer.matches(of: /@name\s*=\s*'([^']+)'/).map { String($0.output.1) }) : []
            includes.append((href, without))
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if skip > 0 { skip -= 1; return }
        if ["direct-parameter", "parameter", "result", "property", "element"].contains(name) { target = .none }
    }

    /// A parameter written as `<parameter><type type="text"/></parameter>` has no `type` attribute.
    private func addChildType(_ type: String, list: Bool) {
        guard var suite = suites.popLast() else { return }
        defer { suites.append(suite) }
        let text = (list ? "list of " : "") + type
        let join = { (old: String) in old.isEmpty ? text : old + "|" + text }
        switch target {
        case .direct:
            let c = suite.commands.count - 1, old = suite.commands[c].direct?.type ?? ""
            suite.commands[c].direct?.type = join(old)
        case .param:
            let c = suite.commands.count - 1, p = suite.commands[c].params.count - 1, old = suite.commands[c].params[p].type
            suite.commands[c].params[p].type = join(old)
        case .result:
            let c = suite.commands.count - 1, old = suite.commands[c].result
            suite.commands[c].result = join(old)
        case .property:
            let c = suite.classes.count - 1, p = suite.classes[c].properties.count - 1, old = suite.classes[c].properties[p].type
            suite.classes[c].properties[p].type = join(old)
        case .element, .none: break
        }
    }
}
