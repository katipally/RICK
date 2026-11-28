import Observation
import RPhone
import UIKit

/// Brings what the share extension left in the App Group inbox into the main chat as a message from the person, through the same send path as the composer: the files are staged like composer attachments and `ThreadModel.send` stores and reads them.
@MainActor
final class ShareIngest {
    private var running = false

    /// Tells the extension which Mac, if any, the app knows, so it offers "Hand to Mac" only when there is one.
    func follow(_ app: AppModel) {
        Task {
            for await name in Observations({ app.work.mac?.name }) { ShareInbox.macName = name }
        }
    }

    /// At launch and on every return to the foreground. A share that arrives while a turn runs waits for it to finish.
    func run(into app: AppModel) async {
        guard !running, app.thread.hasLoaded else { return }
        running = true
        defer { running = false }
        let entries = ShareInbox.pending()
        guard !entries.isEmpty else { return }
        await app.thread.showMain()
        for entry in entries {
            await idle(app.thread)
            let attachments = await Self.stage(entry)
            await app.thread.send(Self.message(entry), media: attachments.map(\.media))
            attachments.forEach(ComposerStaging.discard)
            ShareInbox.discard(id: entry.id)
        }
    }

    private func idle(_ thread: ThreadModel) async {
        for await status in Observations({ thread.status }) {
            switch status {
            case .thinking, .step: continue
            default: return
            }
        }
    }

    /// Handing it to the Mac is a request to the model, which carries it out with its own tool and the Mac's approvals.
    private static func message(_ entry: ShareInbox.Entry) -> String {
        let body = [entry.note, entry.shared].filter { !$0.isEmpty }.joined(separator: "\n\n")
        return entry.destination == .mac ? String(localized: "Hand this to my Mac:") + "\n\n" + body : body
    }

    @concurrent private static func stage(_ entry: ShareInbox.Entry) async -> [ComposerAttachment] {
        entry.files.compactMap { file in
            ShareInbox.url(of: file, in: entry).flatMap { try? ComposerStaging.copy($0, kind: file.kind == .image ? .image : .file) }
        }
    }
}
