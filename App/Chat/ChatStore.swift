import AppKit
import Observation
import RChat
import RStore
import UniformTypeIdentifiers

struct DisplayMessage: Identifiable, Equatable {
    let id: String
    var role: MessageRole
    var text = ""
    var thinking = ""
    var images: [ImageSource] = []
    var isStreaming = false
    var isError = false
    var isStopped = false

    private static func restoredText(_ item: SessionManager.StoredMessage) -> String {
        let text = item.content.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
        return text.isEmpty && item.status == .error ? "The previous reply failed. Try again or start a new conversation." : text
    }

    static func rows(from stored: [SessionManager.StoredMessage]) -> [DisplayMessage] {
        stored.filter { $0.kind == "chat" && ($0.role == .user || $0.role == .assistant) }.map { item in
            DisplayMessage(id: item.id, role: item.role,
                text: restoredText(item),
                thinking: item.content.compactMap { if case .thinking(let t, _) = $0 { t } else { nil } }.joined(),
                images: item.content.compactMap { if case .image(let i) = $0 { i } else { nil } },
                isError: item.status == .error, isStopped: item.status == .aborted)
        }
    }
}

struct Attachment: Identifiable, Equatable {
    let id = UUID().uuidString
    let filename: String
    var image: ImageSource?
    var text: String?
    var isImage: Bool { image != nil }
}

@MainActor @Observable
final class ChatStore {
    enum Phase { case idle, responding }
    let core: RickCore
    let sessions: SessionManager
    var messages: [DisplayMessage] = []
    var input = ""
    var attachments: [Attachment] = []
    var errorText: String?
    var contextNotice: String?
    private(set) var phase: Phase = .idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var transcript: [NeutralMessage] = []
    private var activeSegmentID: String?
    private var lastActivity = Date.distantPast
    private var lastPrompt: [ContentBlock]?

    init(core: RickCore, sessions: SessionManager) { self.core = core; self.sessions = sessions }
    var canSend: Bool { phase == .idle && (!input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) }
    var latestAssistant: DisplayMessage? { messages.last { $0.role == .assistant } }
    var canRetry: Bool { phase == .idle && lastPrompt != nil }

    func addAttachment(_ attachment: Attachment) { if phase == .idle { attachments.append(attachment) } }
    func removeAttachment(_ id: String) { attachments.removeAll { $0.id == id } }
    func chooseAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .text, .sourceCode, .json]
        panel.begin { [weak self] result in
            Task { @MainActor in
                guard result == .OK else { return }
                for url in panel.urls {
                    if let attachment = AttachmentLoader.load(url: url) { self?.addAttachment(attachment) }
                    else { self?.errorText = "Couldn’t read \(url.lastPathComponent). Attach an image or a UTF-8 text file." }
                }
            }
        }
    }

    func send() {
        guard canSend else { return }
        var content: [ContentBlock] = []
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { content.append(.text(text)) }
        for attachment in attachments {
            if let image = attachment.image { content.append(.image(image)) }
            if let text = attachment.text { content.append(.text("Attached file: \(attachment.filename)\n\(text)")) }
        }
        start(content: content)
    }

    private func start(content: [ContentBlock], retry: Bool = false) {
        guard phase == .idle else { return }
        core.refreshModelStatus()
        guard core.modelStatus.isAvailable else {
            errorText = core.modelStatus.detail
            return
        }
        phase = .responding
        errorText = nil
        contextNotice = nil
        let draft = input
        let pendingAttachments = attachments
        input = ""
        attachments = []
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.phase = .idle; self.task = nil; self.lastActivity = .now }
            var assistantID: String?
            var assembled: NeutralMessage?
            var failure: String?
            var aborted = false
            var userPersisted = retry
            do {
                if retry {
                    if let activeSegmentID { try await sessions.resumeSegment(activeSegmentID) }
                    if transcript.last?.role == .assistant { transcript.removeLast() }
                    if let last = messages.last, last.role == .assistant {
                        try await sessions.deactivateMessage(last.id)
                        messages.removeLast()
                    }
                }
                let context = try await sessions.beginUserTurn()
                activeSegmentID = context.segmentID
                if context.startedNewSegment { transcript = []; messages = [] }
                if !retry {
                    let userID = try await sessions.append(role: .user, content: content, status: .complete)
                    userPersisted = true
                    lastPrompt = content
                    transcript.append(NeutralMessage(role: .user, content: content))
                    messages.append(DisplayMessage(id: userID, role: .user,
                        text: content.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n\n"),
                        images: content.compactMap { if case .image(let i) = $0 { i } else { nil } }))
                }
                lastPrompt = content
                try Task.checkCancellation()
                let id = try await sessions.append(role: .assistant, content: [.text("")], status: .streaming,
                    model: AppleFoundationModel.identifier, provider: "apple-local")
                assistantID = id
                messages.append(DisplayMessage(id: id, role: .assistant, isStreaming: true))
                let request = ModelRequest(
                    system: "You are Rick, a helpful AI chat assistant. Answer clearly and honestly.\n" + core.customInstructions,
                    messages: transcript, maxTokens: core.maxReplyTokens)
                for await event in ChatEngine().run(request) {
                    try Task.checkCancellation()
                    guard let index = messages.firstIndex(where: { $0.id == id }) else { continue }
                    switch event {
                    case .textSnapshot(let text): messages[index].text = text
                    case .contextTrimmed:
                        contextNotice = "Using recent turns to fit Apple’s local context. Full conversation saved in History."
                    case .assistantMessage(let message): assembled = message
                    case .failed(let error): failure = error
                    case .aborted: aborted = true
                    case .completed(let reason):
                        if reason == .maxTokens { errorText = "Reply reached the token limit. Ask Rick to continue or adjust the reply budget in Settings." }
                    default: break
                    }
                }
                if Task.isCancelled { aborted = true }
            } catch is CancellationError { aborted = true }
            catch {
                failure = error.localizedDescription
                if !userPersisted { input = draft; attachments = pendingAttachments }
            }
            if let id = assistantID, let index = messages.firstIndex(where: { $0.id == id }) {
                messages[index].isStreaming = false
                messages[index].isStopped = aborted
                var content = assembled?.content ?? []
                if content.isEmpty {
                    if !messages[index].thinking.isEmpty { content.append(.thinking(messages[index].thinking, signature: nil)) }
                    content.append(.text(messages[index].text))
                }
                if !aborted && failure == nil && messages[index].text.isEmpty {
                    failure = "Apple’s local model returned no answer. Try again or start a new conversation."
                }
                if let failure {
                    errorText = failure
                    if messages[index].text.isEmpty {
                        messages[index].text = failure; messages[index].isError = true
                        content = [.text(failure)]
                    }
                }
                let status: MessageRecord.Status = aborted ? .aborted : (failure == nil ? .complete : .error)
                // Stop cancels the inference task. Persist its partial answer in an
                // independent task so database cancellation cannot discard it.
                let savedContent = content
                let save = Task.detached { [sessions] in
                    try await sessions.updateStatus(messageID: id, status: status, content: savedContent)
                }
                do { try await save.value }
                catch { errorText = "Couldn’t save the response: " + error.localizedDescription }
                if failure == nil, !messages[index].text.isEmpty { transcript.append(NeutralMessage(role: .assistant, content: content)) }
            } else if let failure { errorText = failure }
        }
    }

    func interrupt() { task?.cancel() }
    func finishPendingResponse() async { await task?.value }
    func retryLast() {
        guard canRetry, let content = lastPrompt else { return }
        start(content: content, retry: true)
    }
    func conversationDeleted(_ id: String) {
        guard id == activeSegmentID, phase == .idle else { return }
        transcript = []; messages = []; lastPrompt = nil; activeSegmentID = nil
        errorText = nil
    }

    func newSession() {
        guard phase == .idle else { return }
        phase = .responding
        task = Task {
            defer { phase = .idle; task = nil }
            do {
                try await sessions.closeCurrentSegment()
                transcript = []; messages = []; lastPrompt = nil; activeSegmentID = nil
                input = ""; attachments = []; errorText = nil; contextNotice = nil
            } catch { errorText = error.localizedDescription }
        }
    }
    func continueConversation(segmentID: String) {
        guard phase == .idle else { return }
        phase = .responding
        task = Task {
            defer { phase = .idle; task = nil }
            do { try await sessions.resumeSegment(segmentID) }
            catch { errorText = error.localizedDescription; return }
            let stored = await sessions.messages(inSegment: segmentID)
            messages = DisplayMessage.rows(from: stored)
            transcript = stored.filter { $0.status != .error && !$0.content.isEmpty }.map { NeutralMessage(role: $0.role, content: $0.content) }
            activeSegmentID = segmentID
            lastPrompt = transcript.last(where: { $0.role == .user })?.content
            errorText = messages.last?.isError == true ? messages.last?.text : nil
            contextNotice = nil; input = ""; attachments = []; lastActivity = .now
            phase = .idle; task = nil
        }
    }
}
