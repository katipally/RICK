import Foundation
import RHome
import RStore
import RTools

enum MentionAccess: Equatable { case granted, notDetermined, denied }

struct WindowInfo: Equatable, Sendable {
    let id: UInt32
    let owner: String
    let title: String
    let bundleID: String
}

struct PhotoHit: Equatable, Sendable {
    /// `photo:` or `album:` and the library's identifier.
    let ref: String
    let title: String
    let date: Date?
    let count: Int
}

private struct NoContacts: ContactSearching {
    func search(_ query: String, limit: Int) async throws -> [ContactItem] { [] }
}

/// Everything the People, Photos, Windows and Attachments groups read outside the process. The defaults find nothing and are denied, so a test sets only what it needs.
struct MentionSeams: Sendable {
    var contactsAccess: @Sendable () -> MentionAccess = { .denied }
    var requestContacts: @Sendable () async -> Void = {}
    var contacts: any ContactSearching = NoContacts()
    var photosAccess: @Sendable () -> MentionAccess = { .denied }
    var requestPhotos: @Sendable () async -> Void = {}
    var searchPhotos: @Sendable (String) async -> [PhotoHit] = { _ in [] }
    /// A photo's image, or an album's newest few.
    var photoImages: @Sendable (String) async -> [Attachment] = { _ in [] }
    var screenAccess: @Sendable () -> MentionAccess = { .denied }
    var requestScreen: @Sendable () -> Void = {}
    var windows: @Sendable () -> [WindowInfo] = { [] }
    var windowImage: @Sendable (WindowInfo) async -> Attachment? = { _ in nil }
    var recentAttachments: @Sendable () async -> [SavedAttachment] = { [] }
    var savedContent: @Sendable (String) async -> SavedAttachment.Content? = { _ in nil }
}

/// What accepting a row gives the draft: attachments the model reads and a line of text.
struct MentionPayload {
    var attachments: [Attachment] = []
    var text = ""
}

enum MentionCategories {
    static let contactLimit = 8

    /// The rows the four groups offer for `query`, whatever the query: `MentionMatcher` filters them by name.
    /// People and Photos need a query, because a contact book or a photo library has no useful bare listing; Windows and Attachments list at once.
    /// A group without permission returns one row that asks for it or says it was refused, and nothing reads that data.
    static func items(for query: String, seams: MentionSeams) async -> [MentionItem] {
        async let saved = attachmentItems(seams)
        async let people = peopleItems(query, seams)
        async let photos = photoItems(query, seams)
        let windows = windowItems(seams)
        return await saved + people + photos + windows
    }

    private static func attachmentItems(_ seams: MentionSeams) async -> [MentionItem] {
        await seams.recentAttachments().map { saved in
            let when = saved.date.formatted(date: .abbreviated, time: .shortened)
            return MentionItem(group: .attachments, title: saved.name ?? String(localized: "Image from \(when)"), detail: String(localized: "Attached \(when)"), ref: saved.id)
        }
    }

    private static func peopleItems(_ query: String, _ seams: MentionSeams) async -> [MentionItem] {
        switch seams.contactsAccess() {
        case .notDetermined: return [notice(.people, String(localized: "Allow Rick to look in Contacts"), .needsAccess)]
        case .denied: return [notice(.people, String(localized: "Contacts is off for Rick. Open Settings to turn it on."), .denied)]
        case .granted:
            guard !query.isEmpty else { return [] }
            let found = (try? await seams.contacts.search(query, limit: contactLimit)) ?? []
            return found.map { MentionItem(group: .people, title: $0.name, detail: $0.organization.isEmpty ? ($0.emails.first ?? $0.phones.first ?? "") : $0.organization, ref: card($0)) }
        }
    }

    private static func photoItems(_ query: String, _ seams: MentionSeams) async -> [MentionItem] {
        switch seams.photosAccess() {
        case .notDetermined: return [notice(.photos, String(localized: "Allow Rick to look in Photos"), .needsAccess)]
        case .denied: return [notice(.photos, String(localized: "Photos is off for Rick. Open Settings to turn it on."), .denied)]
        case .granted:
            guard !query.isEmpty else { return [] }
            return await seams.searchPhotos(query).map { hit in
                let detail = hit.ref.hasPrefix("album:") ? String(localized: "Album, \(hit.count) photos") : hit.date.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
                return MentionItem(group: .photos, title: hit.title, detail: detail, ref: hit.ref)
            }
        }
    }

    private static func windowItems(_ seams: MentionSeams) -> [MentionItem] {
        switch seams.screenAccess() {
        case .notDetermined: return [notice(.windows, String(localized: "Allow Screen Recording to list windows"), .needsAccess)]
        case .denied: return [notice(.windows, String(localized: "Screen Recording is off for Rick. Open Settings to turn it on."), .denied)]
        case .granted:
            return seams.windows().map { MentionItem(group: .windows, title: $0.title.isEmpty ? $0.owner : "\($0.owner): \($0.title)", detail: String(localized: "Open now"), ref: String($0.id)) }
        }
    }

    private static func notice(_ group: MentionItem.Group, _ title: String, _ access: MentionItem.Access) -> MentionItem {
        MentionItem(group: group, title: title, detail: "", access: access)
    }

    /// One line: name, organization, up to three phones and three emails.
    static func card(_ contact: ContactItem) -> String {
        ([contact.name, contact.organization] + contact.phones.prefix(3) + contact.emails.prefix(3)).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// A quarter of the model's window in characters, so one mention never crowds out the rest of the turn.
    static func characters(contextTokens: Int?) -> Int { RickLimits.Context.mentions(window: contextTokens ?? RickLimits.Context.defaultWindow) }

    static func cap(_ text: String, to characters: Int) -> String {
        text.count > characters ? String(text.prefix(characters)) + "\n[Cut to fit the model's context.]" : text
    }

    /// Asks for the permission a notice row names. Refused or restricted ones need the Settings pane, which `settingsURL` names.
    static func requestAccess(for group: MentionItem.Group, seams: MentionSeams) async {
        switch group {
        case .people: await seams.requestContacts()
        case .photos: await seams.requestPhotos()
        case .windows: seams.requestScreen()
        default: break
        }
    }

    static func settingsURL(for group: MentionItem.Group) -> URL? {
        let pane = switch group {
        case .people: "Privacy_Contacts"
        case .photos: "Privacy_Photos"
        case .windows: "Privacy_ScreenCapture"
        default: ""
        }
        return pane.isEmpty ? nil : URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    /// What the model gets for a picked row, within `characters` of text. Images go in only when the model can see them; otherwise the text says what was picked.
    static func payload(for item: MentionItem, seams: MentionSeams, vision: Bool, characters: Int) async -> MentionPayload {
        switch item.group {
        case .attachments:
            switch await seams.savedContent(item.ref) {
            case .image(let source)?:
                return vision ? MentionPayload(attachments: [Attachment(filename: item.title, image: source)]) : MentionPayload(text: "[\(item.title), which this model cannot see]")
            case .text(let name, let text)?:
                return MentionPayload(attachments: [Attachment(filename: name, text: cap(text, to: characters))])
            case nil:
                return MentionPayload(text: "[\(item.title) is no longer saved]")
            }
        case .people:
            return MentionPayload(text: cap("Contact: \(item.ref)", to: characters))
        case .photos:
            let images = vision ? await seams.photoImages(item.ref) : []
            return images.isEmpty ? MentionPayload(text: "[Photos library item: \(item.title)\(vision ? ", which could not be loaded" : ", which this model cannot see")]") : MentionPayload(attachments: images)
        case .windows:
            guard let window = seams.windows().first(where: { String($0.id) == item.ref }) else { return MentionPayload(text: "[\(item.title) has closed]") }
            let which = window.title.isEmpty ? "A window" : "The \"\(window.title)\" window"
            let line = cap("\(which) of \(window.owner) (bundle \(window.bundleID))", to: characters)
            let image = vision ? await seams.windowImage(window) : nil
            return MentionPayload(attachments: image.map { [$0] } ?? [], text: line)
        default:
            return MentionPayload()
        }
    }
}
