import Foundation
import RHome

/// Once, after Time Travel was removed: offers to delete the screen history an earlier version kept. Either answer ends the offer for good.
@MainActor
enum LegacyTimelineOffer {
    private static let answeredKey = "legacyTimelineOfferAnswered"
    private static let offerID = "legacy-timeline.offer", resultID = "legacy-timeline.result"
    private static let deleteAction = "delete", keepAction = "keep", okAction = "ok"

    static func present(home: RickHome, center: ProactiveCenter, defaults: UserDefaults = .standard) async {
        guard !defaults.bool(forKey: answeredKey) else { return }
        let size = await Task.detached(priority: .utility) { LegacyTimelineData.isPresent(in: home) ? LegacyTimelineData.byteCount(in: home) : nil }.value
        guard let size else { return }
        let offer = Suggestion(id: offerID, urgency: .urgent, confidence: 1, title: String(localized: "Time Travel was removed. Delete old screen history (\(size.formatted(.byteCount(style: .file))))?"),
                               detail: String(localized: "Screenshots and text Rick saved from your screen are still on this Mac."),
                               actions: [.init(id: deleteAction, label: String(localized: "Delete"), role: .primary), .init(id: keepAction, label: String(localized: "Keep"))])
        let decision = center.submit(offer) { action in
            guard action == deleteAction || action == keepAction else { return }
            defaults.set(true, forKey: answeredKey)
            guard action == deleteAction else { return }
            await delete(home: home, size: size, center: center)
        }
        if decision.outcome == .silent, decision.reason == .declined { defaults.set(true, forKey: answeredKey) }
    }

    /// The data is gone by another route, so the offer has nothing left to ask.
    static func settle(center: ProactiveCenter, defaults: UserDefaults = .standard) {
        center.withdraw(id: offerID)
        defaults.set(true, forKey: answeredKey)
    }

    private static func delete(home: RickHome, size: Int64, center: ProactiveCenter) async {
        let ok = Suggestion.Action(id: okAction, label: String(localized: "OK"), role: .primary)
        do {
            let existed = try await Task.detached(priority: .utility) {
                let present = LegacyTimelineData.isPresent(in: home)
                try LegacyTimelineData.remove(in: home)
                return present
            }.value
            guard existed else { return }
            center.submit(Suggestion(id: resultID, urgency: .urgent, confidence: 1, title: String(localized: "Old screen history deleted"),
                                     detail: String(localized: "Freed \(size.formatted(.byteCount(style: .file)))."), actions: [ok]))
        } catch {
            RickLog.error("Could not delete the old screen history: \(error.localizedDescription)")
            center.submit(Suggestion(id: resultID, urgency: .urgent, confidence: 1, title: String(localized: "Couldn’t delete old screen history"),
                                     detail: error.localizedDescription, actions: [ok]))
        }
    }
}
