import RChat
import RCore

/// Says what background tasks report, but only at a quiet moment: nothing is spoken over a reply, a read-back, or the person dictating.
/// Notices wait in a queue and go out together. Whoever owns the transitions calls `flush`; a short poll catches the ones nobody reports.
@MainActor
final class SpokenAnnouncer {
    static let progressGap = Duration.seconds(60)
    private static let queueLimit = 20

    private let replies: SpokenReplies
    private let enabled: () -> Bool
    private let taskResults: () -> Bool
    private let chatIdle: () -> Bool
    private let voiceIdle: () -> Bool
    private let approvalsIdle: () -> Bool
    private let now: () -> ContinuousClock.Instant
    private let recheck: Duration
    private var queue: [String] = []
    private var asking = false
    private var lastProgress: [TaskID: ContinuousClock.Instant] = [:]
    private var polling: Task<Void, Never>?

    /// `enabled` is voice ready; `taskResults` is the speak task results setting, which only gates `enqueue`.
    init(replies: SpokenReplies, enabled: @escaping () -> Bool, taskResults: @escaping () -> Bool, chatIdle: @escaping () -> Bool, voiceIdle: @escaping () -> Bool, approvalsIdle: @escaping () -> Bool,
         now: @escaping () -> ContinuousClock.Instant = { .now }, recheck: Duration = .seconds(1)) {
        self.replies = replies; self.enabled = enabled; self.taskResults = taskResults; self.chatIdle = chatIdle; self.voiceIdle = voiceIdle
        self.approvalsIdle = approvalsIdle; self.now = now; self.recheck = recheck
    }

    func enqueue(_ notice: BackgroundNotice) {
        guard enabled(), taskResults(), let line = Self.line(for: notice) else { return }
        let cutoff = now() - Self.progressGap
        lastProgress = lastProgress.filter { $0.value > cutoff }
        if case .finished = notice.kind { lastProgress[notice.taskID] = nil }
        if case .progress = notice.kind {
            if let last = lastProgress[notice.taskID], now() - last < Self.progressGap { return }
            lastProgress[notice.taskID] = now()
        }
        queue = Array((queue + [line]).suffix(Self.queueLimit))
        if case .question = notice.kind { asking = true }
        flush()
    }

    /// Queues a line that is not a task notice, such as a finished timer.
    func say(_ line: String) {
        guard enabled() else { return }
        queue = Array((queue + [line]).suffix(Self.queueLimit))
        flush()
    }

    /// Speaks the queue if the moment is quiet; otherwise keeps checking until it is or the queue is empty.
    func flush() {
        if !enabled() { queue = []; asking = false }
        let quiet = enabled() && chatIdle() && voiceIdle() && !replies.isSpeaking && approvalsIdle()
        guard queue.isEmpty || quiet else {
            if polling == nil { polling = Task { [weak self] in await self?.poll() } }
            return
        }
        polling?.cancel()
        polling = nil
        guard !queue.isEmpty else { return }
        replies.announce(queue.joined(separator: " "), asking: asking)
        queue = []
        asking = false
    }

    /// Drops what is waiting to be said.
    func clear() {
        queue = []; asking = false
        polling?.cancel(); polling = nil
    }

    private func poll() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: recheck)
            guard !Task.isCancelled else { return }
            flush()
        }
    }

    private static func line(for notice: BackgroundNotice) -> String? {
        switch notice.kind {
        case .finished(let ok, let summary):
            SpokenText.reply(ok ? String(localized: "Your task \(notice.title) finished. \(summary)") : String(localized: "Your task \(notice.title) did not finish. \(summary)"))
        case .question(let question, _): SpokenText.reply(String(localized: "Task \(notice.title) asks: \(question)"))
        case .progress(let text): SpokenText.reply(String(localized: "Task \(notice.title): \(text)"))
        }
    }
}
