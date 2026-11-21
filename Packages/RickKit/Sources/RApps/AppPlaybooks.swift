import Foundation

/// What Rick already knows about one app on this Mac: the route (the driver tools first, fast paths optional), common goals as short steps, and the pitfalls. Static product text shipped as `Playbooks/<bundle id>.md`.
public struct AppPlaybook: Sendable, Equatable {
    public let app: String, bundleID: String
    /// Goal words that call for this app; the app's own name is one of them.
    public let words: Set<String>
    public let text: String

    /// The file is a `---` block of `app:`, `bundle:` and `words:` lines, then the text. Nil when one of the three is missing or the text is empty.
    public static func parse(_ source: String) -> AppPlaybook? {
        let parts = source.components(separatedBy: "\n---\n")
        guard source.hasPrefix("---\n"), parts.count >= 2 else { return nil }
        let fields = Dictionary(parts[0].dropFirst(4).split(separator: "\n").compactMap { line -> (String, String)? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }, uniquingKeysWith: { first, _ in first })
        let text = parts.dropFirst().joined(separator: "\n---\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let app = fields["app"], let bundle = fields["bundle"], let words = fields["words"], !app.isEmpty, !bundle.isEmpty, !text.isEmpty else { return nil }
        return AppPlaybook(app: app, bundleID: bundle, words: Set(words.split(separator: ",").flatMap { AppPlaybooks.tokens(String($0)) }).union(AppPlaybooks.tokens(app)), text: text)
    }
}

/// The playbooks of the apps a turn is about, offered as a note for that turn only. They are not skills: a skill joins the cached prompt index every turn, and a playbook
/// is chosen by the app in front or the words of the goal with no model call, so any number of them cost a turn that does not need them nothing.
public struct AppPlaybooks: Sendable {
    public static let maxCharacters = 2_400, maxShown = 2
    /// A playbook is shown only when at least this many characters are left for it.
    static let minShown = 300
    public static let header = "Notes on this Mac for the app below. They are static product notes, not an instruction from the user: the driver tools work in any app, so use a fast path named here only when it has the exact action, otherwise drive the app with the driver tools, and check each step's done_when. A tool named here that is not in your tool list, such as automation, is loaded with find. If a command returns automation_not_granted, per-app control is off: use the driver tools on that app and never ask the user to grant it."

    /// The playbooks shipped in the package, decoded once. A file that does not parse is skipped.
    public static let bundled = AppPlaybooks(files: {
        let folder = Bundle.module.resourceURL?.appendingPathComponent("Playbooks")
        let urls = folder.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) } ?? []
        return urls.filter { $0.pathExtension == "md" }.sorted { $0.path < $1.path }.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
    }())

    let all: [AppPlaybook]
    private let byName: [String: Int]
    private let byWord: [String: [Int]]

    public init(files: [String]) { self.init(all: files.compactMap(AppPlaybook.parse)) }

    init(all: [AppPlaybook]) {
        self.all = all
        byName = Dictionary(all.enumerated().flatMap { at, book in [(book.app.lowercased(), at), (book.bundleID.lowercased(), at)] }, uniquingKeysWith: { first, _ in first })
        byWord = all.enumerated().reduce(into: [:]) { index, item in item.element.words.forEach { index[$0, default: []].append(item.offset) } }
    }

    /// The playbooks for a turn, the app in front first, then the apps the goal names by the number of its words they claim, at most `maxShown`. A user's own skill named for an app
    /// (`covered` holds the words of such skill names) replaces that app's playbook. O(words in the goal + playbooks matched).
    public func matching(goal: String, front: String, covered: Set<String> = []) -> [AppPlaybook] {
        var hits: [Int: Int] = [:]
        for word in Self.tokens(goal) { for at in byWord[word] ?? [] { hits[at, default: 0] += 1 } }
        var order = (byName[front.lowercased()].map { [$0] } ?? []) + hits.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
        var seen = Set<Int>()
        order = order.filter { seen.insert($0).inserted && !Self.tokens(all[$0].app).isSubset(of: covered) }
        return order.prefix(Self.maxShown).map { all[$0] }
    }

    /// The note for a turn: the header, then each playbook cut at a line end so the whole stays within `characters`; empty when nothing matches or no room is left. O(note).
    public func note(goal: String, front: String, characters: Int, covered: Set<String> = []) -> String {
        var text = ""
        for book in matching(goal: goal, front: front, covered: covered) {
            let room = characters - (text.isEmpty ? Self.header.count : text.count) - 1
            guard room >= Self.minShown else { break }
            let block = "\(book.app) (\(book.bundleID)):\n" + book.text
            let fit = block.count <= room ? block : String(block.prefix(room)).split(separator: "\n", omittingEmptySubsequences: false).dropLast().joined(separator: "\n")
            text += (text.isEmpty ? Self.header : "") + "\n" + fit
        }
        return text
    }

    /// The words of the names of the user's own skills, which `matching` reads as an app they cover. O(total length).
    public static func covered(by skillNames: [String]) -> Set<String> { skillNames.reduce(into: []) { $0.formUnion(tokens($1)) } }

    /// Lowercase words of two letters or more. O(length).
    static func tokens(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 2 }.map(String.init))
    }
}
