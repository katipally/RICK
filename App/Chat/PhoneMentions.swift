import Foundation
import RLink
import RStore

/// The phone's `@` list, read here on the Mac. The phone gets names and the text each one types, and never the file, skill, app, contact, photo or window itself.
/// People, Photos, Windows and Attachments come from the same gated sources as the Mac's own list, so a group Rick has no permission for is simply absent here:
/// the phone cannot grant it, and a row that asks for it would be a dead end.
enum PhoneMentions {
    @MainActor
    static func source(core: RickCore) -> @Sendable (String) async -> [LinkMention] {
        { [weak core] query in
            let skills = await MainActor.run { (core?.enabledSkills ?? []).map { MentionItem(group: .skills, title: $0.name, detail: $0.description) } }
            let apps = await MainActor.run { AppCatalog.shared.refresh(); return AppCatalog.shared.apps }
            let files = query.isEmpty ? [] : await FileSearch.find(query, limit: MentionMatcher.perGroup).map {
                MentionItem(group: .files, title: URL(fileURLWithPath: $0).lastPathComponent, detail: $0)
            }
            let seams = await MainActor.run { core.map { MentionSeams.live(database: $0.database, store: AttachmentStore(directory: $0.home.attachments)) } }
            var gated: [MentionItem] = []
            if let seams { gated = await MentionCategories.items(for: query, seams: seams) }
            return rows(for: query, in: files + skills + apps + gated)
        }
    }

    /// What the phone is told about each row. A person is a name only, with no number or address; a row that only asks for access is dropped.
    static func rows(for query: String, in items: [MentionItem]) -> [LinkMention] {
        MentionMatcher.rows(for: query, in: items).compactMap { row in
            let item = row.item
            guard item.access == .ready else { return nil }
            switch item.group {
            case .files: return LinkMention(group: .files, title: item.title, detail: (URL(fileURLWithPath: item.detail).deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath, insert: item.detail)
            case .skills: return LinkMention(group: .skills, title: item.title, detail: item.detail, insert: "$\(item.title)")
            case .apps: return LinkMention(group: .apps, title: item.title, insert: "Use the \(item.title) app")
            case .attachments: return LinkMention(group: .attachments, title: item.title, detail: item.detail, insert: "the attachment \(item.title)")
            case .people: return LinkMention(group: .people, title: item.title, insert: "my contact \(item.title)")
            case .photos: return LinkMention(group: .photos, title: item.title, detail: item.detail, insert: item.ref.hasPrefix("album:") ? "the photo album \(item.title)" : "the photo \(item.title)")
            case .windows: return LinkMention(group: .windows, title: item.title, detail: item.detail, insert: "the window \(item.title)")
            }
        }
    }
}
