import Foundation
import FoundationModels
import RChat
import RComputer

@Generable public enum ResolveKind: String, Sendable { case person, file, date, here }

@Generable public struct ResolveReference: Sendable {
    public var kind: ResolveKind
    @Guide(description: "person: the name. file: words of the file name, or empty. date: the phrase as written. here: empty") public var text: String
    @Guide(description: "file: type such as pdf") public var type: String?
    @Guide(description: "file: when it was made, such as last week") public var when: String?
}

@Generable public struct ResolveArguments: Sendable {
    public static let limit = 8
    @Guide(description: "Every reference in the request, one entry each", .maximumCount(ResolveArguments.limit)) public var refs: [ResolveReference]
}

/// Turns the references in a request into concrete things before any action: people from Contacts, recent files, dates, and what is on screen.
/// The model names each reference's kind; the host never guesses it from words. Read only.
public struct ResolveTool: Tool, ConcurrentRead, ReadOnlyCall {
    public let name = "resolve"
    public let description = "Resolve the references in a request to real things, once, before acting: a person (Contacts), a file (recent in Downloads, Desktop, Documents), a date, or this/here (the front app's window and selection). Batch every reference in one call."
    let gate: ToolGate
    let contacts: any ContactSearching
    let calendar: Calendar
    let now: @Sendable () -> Date
    let home: URL
    /// The front app's window and selection, or nil when front context is off or nothing is readable.
    let front: @Sendable () async -> FrontSnapshot?

    /// Most entries read from one folder, newest names not guaranteed past it, and most candidates shown for one reference.
    static let scanLimit = 3_000, shown = 3
    static let folders = ["Downloads", "Desktop", "Documents"]

    public func runsUnasked(_ a: ResolveArguments) async -> Bool { await gate.runsUnasked(name, "lookup", ask: { nil }) }

    public func call(arguments a: ResolveArguments) async throws -> String {
        try await gate.run(name, "lookup", "\(a.refs.count) references", ask: { nil }) {
            guard (1...ResolveArguments.limit).contains(a.refs.count) else { throw ChatError.invalidRequest("Give 1 to \(ResolveArguments.limit) references.") }
            // One read of the folders serves every file reference of the call.
            let recent = a.refs.contains { $0.kind == .file } ? await Self.recentFiles(in: Self.folders.map { home.appending(path: $0) }) : []
            var lines: [String] = []
            for (number, ref) in a.refs.enumerated() { lines.append("\(number + 1) \(ref.kind.rawValue) \(JSONValue.string(ref.text).json) -> " + (await resolved(ref, recent: recent))) }
            return Page.clip(lines.joined(separator: "\n"), gate.window)
        }
    }

    private func resolved(_ ref: ResolveReference, recent: [(url: URL, modified: Date)]) async -> String {
        switch ref.kind {
        case .person:
            guard let query = ref.text.nonEmpty else { return "give the name" }
            guard let people = try? await contacts.search(query, limit: 20), !people.isEmpty else { return "no contact matches; ask the user or use another source" }
            let wanted = query.lowercased()
            let ranked = people.sorted { rank($0.name, wanted) < rank($1.name, wanted) }
            return Self.listing(ranked.map { [$0.name, $0.organization.nonEmpty, $0.emails.first, $0.phones.first].compactMap { $0 }.joined(separator: " | ") })
        case .file:
            let span: DateParser.Span?
            if let when = ref.when.nonEmpty {
                do { span = try DateParser(calendar: calendar, now: now()).parse(when) } catch { return error.localizedDescription }
            } else { span = nil }
            let words = (ref.text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)).split { !$0.isLetter && !$0.isNumber }
            let type = ref.type.nonEmpty.map { $0.lowercased().drop { $0 == "." } }
            // `recent` is newest first, so the first matches are the most recent.
            let hits = recent.lazy.filter { file in
                let name = file.url.lastPathComponent.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                return words.allSatisfy { name.contains($0) } && type.map { file.url.pathExtension.lowercased() == $0 } ?? true && span.map { file.modified >= $0.start && file.modified < max($0.end, $0.start.addingTimeInterval(1)) } ?? true
            }.prefix(Self.shown + 1)
            guard !hits.isEmpty else { return "no recent file in Downloads, Desktop or Documents matches; search deeper with files" }
            return Self.listing(hits.map { "\($0.url.path) (\(calendar.compact($0.modified, time: false)))" })
        case .date:
            guard let span = try? DateParser(calendar: calendar, now: now()).parse(ref.text) else { return DateParser.hint }
            if span.hasTime { return calendar.compact(span.start) }
            let last = calendar.date(byAdding: .second, value: -1, to: span.end) ?? span.end
            return calendar.isDate(span.start, inSameDayAs: last) ? calendar.compact(span.start, time: false) : "\(calendar.compact(span.start, time: false)) to \(calendar.compact(last, time: false))"
        case .here:
            return await front()?.line ?? "nothing readable is in front (front context may be off); look with screen_context"
        }
    }

    /// An exact name first, then names that start with the words, then the rest.
    private func rank(_ name: String, _ wanted: String) -> Int {
        let lower = name.lowercased()
        return lower == wanted ? 0 : lower.hasPrefix(wanted) ? 1 : 2
    }

    /// The best match, then the next ones. The model picks the first when the reference is ambiguous and says so.
    private static func listing(_ options: [String]) -> String {
        guard let best = options.first else { return "none" }
        let others = options.dropFirst().prefix(shown - 1)
        return best + (others.isEmpty ? "" : " [also: " + others.joined(separator: "; ") + "]") + (options.count > shown ? " [more matches exist]" : "")
    }

    /// Files directly in `folders`, newest first. Reads at most `scanLimit` entries per folder and never descends, so a huge folder costs a bounded read. O(F log F) for F entries read.
    private static func recentFiles(in folders: [URL]) async -> [(url: URL, modified: Date)] {
        await Task.detached(priority: .userInitiated) { scan(folders) }.value
    }

    private static func scan(_ folders: [URL]) -> [(url: URL, modified: Date)] {
        var files: [(url: URL, modified: Date)] = []
        for folder in folders {
            guard let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]) else { continue }
            var read = 0
            for case let url as URL in entries {
                read += 1
                if read > scanLimit { break }
                guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), values.isRegularFile == true, let modified = values.contentModificationDate else { continue }
                files.append((url, modified))
            }
        }
        return files.sorted { $0.modified > $1.modified }
    }
}

extension RickTools {
    /// `resolve`, built for one turn from the system's contacts, clock and front-app reader. Kept out of `make` so `ToolDeferral` can pin it from the window that can spare it.
    public static func resolve(_ system: ToolSystem, approver: Approver, trace: ToolTrace, taskID: TaskID? = nil, caller: String = "chat") -> any Tool {
        ResolveTool(gate: ToolGate(approver: approver, trace: trace, taskID: taskID, caller: caller), contacts: system.contacts, calendar: system.calendar, now: system.now, home: system.home, front: system.front)
    }
}
