import Foundation
import RLink

/// The phone's `@` list, read here on the Mac. The phone gets names and the text each one types, and never the file, skill or app itself.
enum PhoneMentions {
    @MainActor
    static func source(core: RickCore) -> @Sendable (String) async -> [LinkMention] {
        { [weak core] query in
            let skills = await MainActor.run { (core?.enabledSkills ?? []).map { MentionItem(group: .skills, title: $0.name, detail: $0.description) } }
            let apps = await MainActor.run { AppCatalog.shared.refresh(); return AppCatalog.shared.apps }
            let files = query.isEmpty ? [] : await FileSearch.find(query, limit: MentionMatcher.perGroup).map {
                MentionItem(group: .files, title: URL(fileURLWithPath: $0).lastPathComponent, detail: $0)
            }
            return MentionMatcher.rows(for: query, in: files + skills + apps).map { row in
                let item = row.item
                switch item.group {
                case .files: return LinkMention(group: .files, title: item.title, detail: (URL(fileURLWithPath: item.detail).deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath, insert: item.detail)
                case .skills: return LinkMention(group: .skills, title: item.title, detail: item.detail, insert: "$\(item.title)")
                default: return LinkMention(group: .apps, title: item.title, insert: "Use the \(item.title) app")
                }
            }
        }
    }
}
