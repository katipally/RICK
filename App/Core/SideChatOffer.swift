import Foundation
import RChat
import RHome
import RStore

/// Offers to move a topic out of today's chat once it has outgrown it: it ran across days, or it has handed off several tasks. Nothing moves until the person says Move.
@MainActor
final class SideChatOffer {
    static let moveAction = "move", keepAction = "keep"
    static let taskThreshold = 3, searchDays = 14, keywordCount = 3
    private static let offeredLimit = 200

    private let center: ProactiveCenter
    private let sessions: SessionManager
    private let tasks: TaskStore
    private let isOn: @MainActor () -> Bool
    private let move: @MainActor (_ topic: String, _ keywords: [String], _ chatID: String) async -> Void
    private var offered: [String] = []
    /// When each chat's earlier-day search last ran, so a run of quick turns searches once.
    private var searched: [String: ContinuousClock.Instant] = [:]
    private static let searchCooldown: Duration = .seconds(600)

    init(center: ProactiveCenter, sessions: SessionManager, tasks: TaskStore, isOn: @escaping @MainActor () -> Bool,
         move: @escaping @MainActor (String, [String], String) async -> Void) {
        self.center = center; self.sessions = sessions; self.tasks = tasks; self.isOn = isOn; self.move = move
    }

    /// The longest distinct words of a message, which name what it is about. O(n log n) for n words.
    static func keywords(in words: String) -> [String] {
        var seen: Set<String> = []
        let distinct = words.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 5 && seen.insert($0).inserted }
        return Array(distinct.sorted { $0.count > $1.count }.prefix(keywordCount))
    }

    private static var mayWake: Bool {
        let system = ProcessInfo.processInfo
        return !system.isLowPowerModeEnabled && !system.onLowBattery && system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    /// Looks once per chat, after a turn: two cheap questions, one index read each. Nothing runs for a side chat or when proactive nudges are off.
    func consider(words: String, chatID: String, now: Date = .now) async {
        guard isOn(), !offered.contains(chatID), let chat = await sessions.segment(chatID), !chat.side else { return }
        let keywords = Self.keywords(in: words)
        let ranTasks = ((try? await tasks.recent(limit: 50, excluding: TaskRecord.chatOrigin)) ?? []).filter { $0.conversation == chatID && $0.origin != TaskRecord.telegramOrigin }.count >= Self.taskThreshold
        var acrossDays = false
        if !ranTasks, keywords.count >= 2, Self.mayWake, searched[chatID].map({ ContinuousClock.now - $0 >= Self.searchCooldown }) ?? true {
            if searched.count > Self.offeredLimit { searched.removeAll() }
            searched[chatID] = .now
            if let page = try? await sessions.search(keywords.joined(separator: " "), limit: 5, from: now.addingTimeInterval(-Double(Self.searchDays) * 86_400), excluding: chatID) {
                acrossDays = page.hits.contains { !Calendar.autoupdatingCurrent.isDate($0.summary.lastActivityAt, inSameDayAs: now) }
            }
        }
        guard ranTasks || acrossDays, !offered.contains(chatID) else { return }
        offered.append(chatID)
        if offered.count > Self.offeredLimit { offered.removeFirst() }
        let named = keywords.joined(separator: " ")
        let topic = named.isEmpty ? String(localized: "This topic") : named.prefix(1).uppercased() + named.dropFirst()
        // Task handoffs are a strong signal and reach the pill at normal volume; a topic seen only across days waits for "brief me".
        let suggestion = Suggestion(id: "side-chat.\(chatID)", kind: .sideChat, urgency: ranTasks ? .normal : .low, confidence: ranTasks ? 0.85 : 0.6, title: String(localized: "This is turning into a project"),
                                    detail: String(localized: "Move \(topic) to its own side chat? Today’s chat keeps a link."), links: .init(chatId: chatID), expires: now.addingTimeInterval(24 * 3_600),
                                    actions: [.init(id: Self.moveAction, label: String(localized: "Move"), role: .primary), .init(id: Self.keepAction, label: String(localized: "Keep here"))])
        center.submit(suggestion) { [weak self] action in
            if action == Self.moveAction { await self?.move(topic, keywords, chatID) }
        }
    }
}
