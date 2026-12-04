import Foundation
import UserNotifications

/// The notification categories that carry suggested answers as buttons. A category holds fixed button titles, so each distinct set of suggestions needs a category of its own, registered at runtime. The notification
/// content extension can only name categories in its Info.plist, so the ids come from a fixed pool of `slots`; a set keeps its slot while it is among the most recent `slots` sets, and the oldest set gives its slot up,
/// taking its delivered notifications with it, since their buttons would otherwise show another set's words.
/// The app and the notification service extension both assign slots, so the assignment lives in the App Group.
enum ReplyCategories {
    /// Listed in the content extension's Info.plist; keep the two in step.
    static let slots = 12
    static let plainReply = "rick.reply"
    static let replyField = "rick.reply.field"
    static let quickPrefix = "rick.quick."
    private static let storeKey = "rick.reply.categories"
    private static let lock = NSLock()

    private struct Entry: Codable { var slot: Int, replies: [String] }

    static func id(slot: Int) -> String { "\(plainReply).\(slot)" }

    static func replyAction() -> UNTextInputNotificationAction {
        UNTextInputNotificationAction(identifier: replyField, title: String(localized: "Reply"), options: [.authenticationRequired], icon: UNNotificationActionIcon(systemImageName: "arrowshape.turn.up.left"),
                                      textInputButtonTitle: String(localized: "Send"), textInputPlaceholder: String(localized: "Reply to Rick"))
    }

    /// `grouped` categories stack per thread, and the collapsed stack says how many more there are.
    static func make(_ id: String, _ actions: [UNNotificationAction], grouped: Bool = false) -> UNNotificationCategory {
        UNNotificationCategory(identifier: id, actions: actions, intentIdentifiers: [], hiddenPreviewsBodyPlaceholder: String(localized: "Rick replied"),
                               categorySummaryFormat: grouped ? String(localized: "%u more from Rick") : nil, options: [])
    }

    /// What every alert that carries Rick's words shares: one stack per thread and a normal interruption, since the person asked for the answer. Not time sensitive.
    static func arrange(_ content: UNMutableNotificationContent, thread: String) {
        content.threadIdentifier = thread
        content.interruptionLevel = .active
        content.relevanceScore = 1
    }

    /// The words of the suggestion a tapped button stands for.
    static func quickReply(_ action: String, in replies: [String]) -> String? {
        guard action.hasPrefix(quickPrefix), let index = Int(action.dropFirst(quickPrefix.count)), replies.indices.contains(index) else { return nil }
        return replies[index]
    }

    /// The categories of the slots in use.
    static func registered() -> Set<UNNotificationCategory> { Set(load().map(slotCategory)) }

    /// The category for a notification with these suggestions, registered before it returns so a notification added next finds it. O(slots).
    static func category(for replies: [String]) async -> String {
        guard !replies.isEmpty else { return plainReply }
        let (slot, evicted, isNew) = assign(replies)
        guard isNew else { return id(slot: slot) }
        let center = UNUserNotificationCenter.current()
        if let evicted {
            let stale = id(slot: evicted)
            let delivered = await center.deliveredNotifications().filter { $0.request.content.categoryIdentifier == stale }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: delivered)
        }
        // Registration replaces everything, so the other categories are read back and kept; the app registers its own at launch, the extension must not wipe them.
        let own = Set((0..<slots).map(id))
        let others = await center.notificationCategories().filter { !own.contains($0.identifier) }
        center.setNotificationCategories(others.union(registered()))
        // Registration reaches the notification daemon asynchronously; a round trip makes sure it has landed.
        _ = await center.notificationCategories()
        return id(slot: slot)
    }

    private static func slotCategory(_ entry: Entry) -> UNNotificationCategory {
        let answers = entry.replies.enumerated().map { index, text in
            UNNotificationAction(identifier: quickPrefix + String(index), title: text, options: [.authenticationRequired])
        }
        return make(id(slot: entry.slot), answers + [replyAction()], grouped: true)
    }

    /// Finds or gives out the slot of `replies`, and which slot it took from another set. The read and the write happen under one lock; two processes can still race, which costs a button set at worst.
    private static func assign(_ replies: [String]) -> (slot: Int, evicted: Int?, isNew: Bool) {
        lock.withLock {
            var entries = load()
            if let found = entries.firstIndex(where: { $0.replies == replies }) {
                let entry = entries.remove(at: found)
                entries.append(entry)
                save(entries)
                return (entry.slot, nil, false)
            }
            let evicted = entries.count < slots ? nil : entries.removeFirst().slot
            let slot = evicted ?? (0..<slots).first { free in !entries.contains { $0.slot == free } } ?? 0
            entries.append(Entry(slot: slot, replies: replies))
            save(entries)
            return (slot, evicted, true)
        }
    }

    private static var defaults: UserDefaults? { UserDefaults(suiteName: ThreadPeek.group) }

    private static func load() -> [Entry] {
        (defaults?.data(forKey: storeKey).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []).filter { $0.slot < slots }
    }

    private static func save(_ entries: [Entry]) { defaults?.set(try? JSONEncoder().encode(entries), forKey: storeKey) }
}
