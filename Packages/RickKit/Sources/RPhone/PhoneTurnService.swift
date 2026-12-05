import Foundation
import ImageIO
import RChat
import RCore
import RHome
import RStore
import RSync
import RToolsCore
import RTurn
import UniformTypeIdentifiers
import os
#if canImport(UIKit)
import BackgroundTasks
import UIKit
#endif

/// A file the person attached, already inside the app container.
public struct PhoneAttachment: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case image, file }
    public var kind: Kind
    public var name: String
    public var url: URL
    public init(kind: Kind, name: String, url: URL) { self.kind = kind; self.name = name; self.url = url }
}

public enum ThreadStatus: Sendable, Equatable { case idle, thinking, step(String), needsYou(String), macWorking(String), failed(String) }

/// What the screen shows of a running turn. `.reply` carries the whole reply so far, so a newer one replaces an older one.
/// `reacted` means Rick put a reaction on the person's message, which the thread reads again from the store. `ended` comes after `finished`, once a new turn may start.
public enum TurnUIUpdate: Sendable { case replyStarted(id: String), reply(id: String, Reply), status(ThreadStatus), reacted, finished(TurnResult), ended }

public enum PhoneTurnError: Error, LocalizedError, Equatable {
    case busy, needsICloud, nothingToRetry, nothingToSend
    case heldElsewhere(String)
    case unsupported(String)
    case imageTooLarge(String)

    public var errorDescription: String? {
        switch self {
        case .busy: String(localized: "Rick is still replying. Wait for it to finish.", bundle: .module, comment: "Shown when a message is sent while a reply is running")
        case .needsICloud: String(localized: "Needs iCloud to avoid answering twice", bundle: .module, comment: "Shown when a synced thread cannot reach iCloud to claim it")
        case .nothingToRetry: String(localized: "There is no message to try again.", bundle: .module, comment: "Shown when retry has no earlier message")
        case .nothingToSend: String(localized: "Write a message or attach a file.", bundle: .module, comment: "Shown when a message is empty")
        case .heldElsewhere(let device): String(localized: "Rick is updating this chat on \(device). Try again in a moment.", bundle: .module, comment: "Shown when another device holds the thread; the argument is its name")
        case .unsupported(let name): String(localized: "Rick can read images, PDFs, Office documents, web pages, and text or code files. “\(name)” is another kind of file.", bundle: .module, comment: "Shown for an attachment of an unsupported type; the argument is its name")
        case .imageTooLarge(let name): String(localized: "“\(name)” is over \(ImageLimits.maxBytes / 1_000_000) MB, the most an image can be.", bundle: .module, comment: "Shown for a picture over the size limit; the arguments are its name and the limit in megabytes")
        }
    }
}

/// What the screen calls to run a turn on the phone. It owns the one running turn: the throttled stream of updates, and the end of the turn when the person stops it or the app is left.
@MainActor public final class PhoneTurnService {
    /// Newest values win, with room for the few updates that must not be lost between two frames (a reply starting, a status, the end).
    public nonisolated let updates: AsyncStream<TurnUIUpdate>
    private nonisolated let continuation: AsyncStream<TurnUIUpdate>.Continuation
    /// Messages sent while a turn runs. The loop takes them in between rounds; what is left when the turn ends is the caller's to send or give back.
    public nonisolated let steering = SteerQueue()
    private let runner: TurnRunner
    private let kit: PhoneTurnKit
    private let leases: any ThreadLeasing
    private let sessions: SessionManager
    private var turn: Task<Void, Never>?
    private var busy = false
    private var lastPrompt: (content: [ContentBlock], words: String)?
    private var runningSegment: String?
    #if canImport(UIKit)
    private var grace = UIBackgroundTaskIdentifier.invalid
    /// The system task that keeps the running turn going in the background once it starts, and the identifier of the one asked for.
    private var continued: BGContinuedProcessingTask?
    private var continuedID: String?
    #endif

    static let continuePrompt = "Continue from where you stopped."
    /// How many of a thread's newest messages `storedPrompt` looks through for the person's last one.
    private static let retryLookback = 20
    /// Under the wildcard `BGTaskSchedulerPermittedIdentifiers` entry in the app's Info.plist.
    static let continuedPrefix = "com.katipally.rick.ios.turn."
    /// The thread of a turn the system cut off in the background, kept in defaults so it survives the app being ended while away.
    static let interruptedKey = "rick.turn.interrupted"
    /// A turn cut off longer ago than this is left as it stopped, with its Continue button, rather than resumed out of the blue.
    static let resumeWindow: TimeInterval = 3_600

    public var isRunning: Bool { busy }

    /// Returns when the running turn has ended and its reply is stored; at once when none runs.
    public func finishedRunning() async { await turn?.value }
    /// Told after a turn's reply is stored and its thread is given back, with that thread. The app uses it to notify when nobody is looking at the reply.
    public var onFinished: (@Sendable (_ segment: String, _ result: TurnResult) async -> Void)?

    public init(runner: TurnRunner, kit: PhoneTurnKit, leases: any ThreadLeasing, sessions: SessionManager) {
        self.runner = runner; self.kit = kit; self.leases = leases; self.sessions = sessions
        (updates, continuation) = AsyncStream.makeStream(of: TurnUIUpdate.self, bufferingPolicy: .bufferingNewest(16))
    }

    deinit { continuation.finish() }

    // MARK: starting

    /// Returns once the person's message is stored and the turn is running on its own task; the reply arrives through `updates`. `replyTo` is a message of the thread the person answers.
    public func send(text: String, mentions: [Mention] = [], attachments: [PhoneAttachment], in segment: String, replyTo: String? = nil) async throws {
        try await start(.existing(segment), in: segment, words: text, replyTo: replyTo) {
            let content = try await AttachmentContent.blocks(text: text, mentions: mentions, attachments: attachments, characters: await self.kit.attachmentCharacters())
            self.lastPrompt = (content, text)
            return content
        }
    }

    public func retry(in segment: String) async throws {
        let last = if let last = lastPrompt { last } else { try await storedPrompt(in: segment) }
        try await start(.retry(segment), in: segment, words: last.words) { last.content }
    }

    /// Takes back the person's message `messageID` and everything after it, then answers it again from the same words and attachments.
    public func replay(from messageID: String, in segment: String) async throws {
        guard let message = await sessions.message(messageID), message.role == .user else { throw PhoneTurnError.nothingToRetry }
        let words = message.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
        lastPrompt = nil
        try await start(.retry(segment), in: segment, words: words, rewind: { [runner] in try await runner.truncate(segment, from: messageID, keeping: true) }) { message.content }
    }

    /// Takes back the message `messageID` (unless `keeping`) and everything after it. The thread's lease is held for the change, so no other device writes into it meanwhile.
    public func truncate(from messageID: String, keeping: Bool = false, in segment: String) async throws {
        guard !busy else { throw PhoneTurnError.busy }
        let lease = try await acquireLease(segment)
        do { try await runner.truncate(segment, from: messageID, keeping: keeping) } catch {
            if let lease { await leases.release(lease) }
            throw error
        }
        lastPrompt = nil
        if let lease { await leases.release(lease) }
    }

    /// After a relaunch nothing is held in memory, so the thread's newest message from the person stands in. The runner reads that message's attachments from the store itself.
    private func storedPrompt(in segment: String) async throws -> (content: [ContentBlock], words: String) {
        let recent = await sessions.recentMessages(inSegment: segment, limit: Self.retryLookback)
        guard let user = recent.last(where: { $0.role == .user }) else { throw PhoneTurnError.nothingToRetry }
        return (user.content, user.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n"))
    }

    /// Goes on from the last reply after a turn ended at a limit. The person's Continue also lets one more turn past this month's spending limit; a resume after the system cut a turn off does not.
    public func continueAfterLimit(in segment: String, passingSpendLimit: Bool = false) async throws {
        try await start(.continuing(segment), in: segment, words: Self.continuePrompt) {
            if passingSpendLimit { await kit.passSpendLimit() }
            return [.text(Self.continuePrompt)]
        }
    }

    /// `rewind` runs once the thread is leased and before the turn opens, for a turn that first takes messages back.
    private func start(_ target: TurnRunner.Target, in segment: String, words: String, replyTo: String? = nil, rewind: (@Sendable () async throws -> Void)? = nil, content: () async throws -> [ContentBlock]) async throws {
        guard !busy else { throw PhoneTurnError.busy }
        busy = true
        do {
            let blocks = try await content()
            if let rewind {
                let lease = try await acquireLease(segment)
                do { try await rewind() } catch {
                    if let lease { await leases.release(lease) }
                    throw error
                }
                if let lease { await leases.release(lease) }
            }
            let opened = try await runner.open(target, content: blocks, source: .notch, replyTo: replyTo)
            launch(opened, content: blocks, words: words)
        } catch {
            busy = false
            throw error
        }
    }

    /// One writer per thread. When iCloud cannot be reached, a thread it has never seen runs without a lease, since no other device can hold it; a synced one waits.
    private func acquireLease(_ segment: String) async throws -> ThreadLease? {
        do { return try await leases.acquire(segment: segment) }
        catch ThreadLeaseError.heldElsewhere(let device) { throw PhoneTurnError.heldElsewhere(device) }
        catch ThreadLeaseError.needsICloud {
            guard await kit.hasSynced(segment: segment) else { return nil }
            throw PhoneTurnError.needsICloud
        }
    }

    private func launch(_ opened: TurnRunner.Opened, content: [ContentBlock], words: String) {
        let (runner, kit, sessions, steering) = (runner, kit, sessions, steering)
        let pipe = TurnPipe(continuation: continuation)
        let onEnd: @MainActor @Sendable () -> Void = { [weak self] in self?.turnEnded() }
        let onRound: @MainActor @Sendable () -> Void = { [weak self] in self?.roundEnded() }
        let finished = onFinished
        continuation.yield(.status(.thinking))
        let running = Task.detached(priority: .userInitiated) {
            if let id = opened.userMessageID {
                do { try await sessions.record(via: TurnChannel.phone.rawValue, for: id) } catch { RickLog.error("Could not mark a message as from the phone: \(error.localizedDescription)") }
            }
            let recorder = await TurnRecorder.begin(goal: words, origin: TaskRecord.chatOrigin, conversation: opened.segmentID, store: kit.tasks)
            var job = TurnJob(taskID: recorder?.taskID, source: .notch, prompt: words, content: content, userWords: words)
            job.channel = .phone
            job.steer = steering
            job.messageID = opened.userMessageID
            job.spend = (.chat, "")
            let result = await runner.run(job, in: opened.segmentID, recorder: recorder) { update in
                pipe.observe(update)
                if case .event(.toolFinished) = update { await onRound() }
            }
            pipe.finish(result)
            await onEnd()
            await finished?(opened.segmentID, result)
        }
        turn = running
        runningSegment = opened.segmentID
        continueInBackground(words)
    }

    private func turnEnded() {
        turn = nil
        busy = false
        runningSegment = nil
        endGrace()
        endContinued()
        continuation.yield(.ended)
    }

    // MARK: ending

    /// Cancels the model request in the same turn of the run loop, and returns once the partial reply is stored. The person stopped it, so it is never resumed:
    /// with `runningSegment` cleared, a `cut` that lands before the turn ends stores nothing.
    public func stop() async {
        runningSegment = nil
        UserDefaults.standard.removeObject(forKey: Self.interruptedKey)
        let running = turn
        running?.cancel()
        await running?.value
    }

    /// The app left the screen. A turn the system keeps going (`continueInBackground`) runs on; any other gets the short grace the system grants and is cut off when it runs out.
    /// A cut-off reply is stored as interrupted with its text so far, and `takeInterrupted` hands its thread back to go on. Without UIKit the grace is zero.
    public func sceneDidBackground() {
        guard busy else { return }
        #if canImport(UIKit)
        guard grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "com.katipally.rick.turn") { [weak self] in self?.graceExpired() }
        #else
        turn?.cancel()
        #endif
    }

    public func sceneDidForeground() { endGrace() }

    /// The thread of a turn the system cut off in the background within `resumeWindow`, once its reply is stored, for the app to go on from where it stopped. Taking it clears it.
    public func takeInterrupted() async -> String? {
        await finishedRunning()
        let defaults = UserDefaults.standard
        guard let kept = defaults.dictionary(forKey: Self.interruptedKey) else { return nil }
        defaults.removeObject(forKey: Self.interruptedKey)
        guard let segment = kept["segment"] as? String, let at = kept["at"] as? Date, Date.now.timeIntervalSince(at) < Self.resumeWindow else { return nil }
        return segment
    }

    /// Ends the running turn for want of background time, keeping its thread to go on from.
    private func cut() {
        if let segment = runningSegment { UserDefaults.standard.set(["segment": segment, "at": Date.now] as [String: Any], forKey: Self.interruptedKey) }
        turn?.cancel()
    }

    #if canImport(UIKit)
    private func graceExpired() {
        if continued == nil { cut() }
        endGrace()
    }
    #endif

    private func endGrace() {
        #if canImport(UIKit)
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
        #endif
    }

    // MARK: continuing in the background

    /// Asks iOS to keep a turn the person started going if they leave the app; iOS shows its progress and lets them cancel it. Asked only from the foreground, the one place iOS takes it,
    /// so a turn from a notification reply or a shortcut keeps the grace alone. Refused, the turn runs on the grace and resumes on return if it is cut off.
    private func continueInBackground(_ words: String) {
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else { return }
        let id = Self.continuedPrefix + UUID().uuidString
        continuedID = id
        // `@Sendable`, so the handler is not tied to the main actor: iOS calls it on a queue of its own.
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { @Sendable [weak self] task in
            nonisolated(unsafe) let started = task
            Task { @MainActor in self?.adopt(started) }
        }
        guard registered else { return }
        let title = String(localized: "Rick is replying", bundle: .module, comment: "Title of the system progress shown while a reply finishes in the background")
        let subtitle = String(words.prefix(80))
        Task.detached(priority: .userInitiated) {
            let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: subtitle)
            request.strategy = .fail
            do { try await BGTaskScheduler.shared.submitTaskRequest(request) } catch { RickLog.info("A reply will not continue in the background: \(RickLog.kind(error), privacy: .public)") }
        }
        #endif
    }

    #if canImport(UIKit)
    /// The system started the task asked for. One that comes after its turn ended is closed at once.
    private func adopt(_ task: BGTask) {
        guard let task = task as? BGContinuedProcessingTask, busy, task.identifier == continuedID else { return task.setTaskCompleted(success: true) }
        continued = task
        task.progress.totalUnitCount = Int64(TurnBudget.standard.rounds)
        task.expirationHandler = { @Sendable [weak self] in Task { @MainActor in self?.continuedExpired() } }
    }

    /// iOS took the time back, or the person cancelled it from the system progress. A turn still on screen runs on; one in the background is cut off and goes on when the app is back.
    /// iOS reports both the same way, so only a Stop in Rick (`stop`) counts as the person's cancel.
    private func continuedExpired() {
        guard let task = continued else { return }
        continued = nil
        if UIApplication.shared.applicationState != .active { cut() }
        task.setTaskCompleted(success: false)
    }
    #endif

    /// The system reads progress to tell a working task from a stuck one, so each round the turn finishes moves it, never to the total before the turn ends.
    private func roundEnded() {
        #if canImport(UIKit)
        guard let progress = continued?.progress else { return }
        progress.completedUnitCount = min(progress.completedUnitCount + 1, progress.totalUnitCount - 1)
        #endif
    }

    private func endContinued() {
        #if canImport(UIKit)
        continuedID = nil
        guard let task = continued else { return }
        continued = nil
        task.progress.completedUnitCount = task.progress.totalUnitCount
        task.setTaskCompleted(success: true)
        #endif
    }
}

/// The message as the model reads it. Runs off the main actor: it decodes images and reads files. Images are scaled and encoded to `ImageLimits`, and a file is read by the Mac's extractor into an
/// `AttachedFile` text block cut to `characters`, so it syncs and shows like a file attached on the Mac.
enum AttachmentContent {
    /// A PDF is read on its own task. At `pdfDeadline` it is told to stop and keep the pages read so far; if it still has not answered `pdfGrace` later it is left behind.
    /// Measured: no.
    static let pdfDeadline = Duration.seconds(10), pdfGrace = Duration.seconds(2)

    @concurrent static func blocks(text: String, mentions: [Mention] = [], attachments: [PhoneAttachment], characters: Int) async throws -> [ContentBlock] {
        var blocks: [ContentBlock] = text.allSatisfy(\.isWhitespace) ? [] : MentionedText.blocks(text, mentions: mentions)
        for attachment in attachments {
            switch attachment.kind {
            case .image: blocks.append(.image(ImageSource(mediaType: "image/jpeg", base64Data: try jpeg(at: attachment.url, named: attachment.name).base64EncodedString(), name: attachment.name)))
            case .file: blocks.append(.text(AttachedFile.block(name: attachment.name, text: try await fileText(attachment, characters: characters))))
            }
        }
        guard !blocks.isEmpty else { throw PhoneTurnError.nothingToSend }
        return blocks
    }

    private static func jpeg(at url: URL, named name: String) throws -> Data {
        if let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > ImageLimits.maxBytes { throw PhoneTurnError.imageTooLarge(name) }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: ImageLimits.maxDimension, kCGImageSourceShouldCacheImmediately: true]
        let data = NSMutableData()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw PhoneTurnError.unsupported(name) }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: ImageLimits.jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw PhoneTurnError.unsupported(name) }
        return data as Data
    }

    /// The file's words cut to `characters`. A file the Mac would also refuse by type (audio, video, an archive, iWork, old Office) is an error; one it reads by type but could not this time keeps
    /// its name and tells the model why it was not read, so the answer can say so.
    static func fileText(_ file: PhoneAttachment, characters: Int) async throws -> String {
        let (url, limit) = (file.url, characters * 4)
        if let why = ContentExtractor.skipReason(forName: url.lastPathComponent) { return unread(why) }
        let extracted: ExtractedText
        if ContentExtractor.kind(of: url.lastPathComponent) == nil {
            guard let text = ContentExtractor.plainText(url, limit: limit) else { throw PhoneTurnError.unsupported(file.name) }
            extracted = text
        } else {
            do { extracted = try await read(url, limit: limit) } catch let failure as ContentExtractor.Failure {
                switch failure {
                case .skipped(let why), .failed(let why), .unavailable(let why): return unread(why)
                }
            }
        }
        return extracted.text.isEmpty ? unread("it has no text") : ContentExtractor.fit(extracted, characters: characters)
    }

    private static func unread(_ why: String) -> String { "[Rick did not read this file: \(why)]" }

    /// O(bytes read). PDFKit text extraction can run away on some files and there is no child process to end here, so a PDF is bounded by the page and byte caps, then by the deadline.
    /// A page that never returns cannot be interrupted: its task is left behind holding only the text made so far, which `limit` bounds.
    private static func read(_ url: URL, limit: Int) async throws -> ExtractedText {
        guard ContentExtractor.kind(of: url.lastPathComponent) == .pdf else { return try ContentExtractor.extractInProcess(url, limit: limit) }
        let stop = OSAllocatedUnfairLock(initialState: false)
        let reading = Task.detached(priority: .userInitiated) { try ContentExtractor.extractInProcess(url, limit: limit) { stop.withLock { $0 } } }
        return try await withThrowingTaskGroup(of: ExtractedText?.self) { group in
            group.addTask { try await reading.value }
            group.addTask {
                try await Task.sleep(for: pdfDeadline)
                stop.withLock { $0 = true }
                try await Task.sleep(for: pdfGrace)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let text = first else { throw ContentExtractor.Failure.failed("it took too long to read") }
            return text
        }
    }
}

/// The one source of a turn's updates. A streaming reply changes at every token, so it is passed on at most every 33 ms (66 ms in Low Power Mode): the first at once, the newest of the rest after the gap.
/// The gap is one sleeping task that ends, never a repeating timer.
private final class TurnPipe: Sendable {
    private struct State: Sendable {
        var last: ContinuousClock.Instant?
        var pending: (id: String, reply: Reply)?
        var trailing: Task<Void, Never>?
        var macGoal: String?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let continuation: AsyncStream<TurnUIUpdate>.Continuation

    init(continuation: AsyncStream<TurnUIUpdate>.Continuation) {
        self.continuation = continuation
        state = .init(initialState: State())
    }

    func observe(_ update: TurnUpdate) {
        switch update {
        case .reply(let id, let reply): show(id, reply)
        case .replyStarted(let id):
            settle()
            continuation.yield(.replyStarted(id: id))
        case .event(.toolStarted(let name, _, _, let argument)):
            if name == MacHandoffTool.toolName { state.withLock { $0.macGoal = argument } }
            continuation.yield(.status(.step(name.replacingOccurrences(of: "_", with: " "))))
        case .event(.toolFinished(let name, _, let status, _, _)):
            if name == MacHandoffTool.toolName, status != .done { state.withLock { $0.macGoal = nil } }
            if name == ReactTool.toolName, status == .done { continuation.yield(.reacted) }
            continuation.yield(.status(.thinking))
        case .event, .userMessage: break
        }
    }

    func finish(_ result: TurnResult) {
        settle()
        let goal = state.withLock { $0.macGoal }
        continuation.yield(.status(result.failure.map(ThreadStatus.failed) ?? goal.map(ThreadStatus.macWorking) ?? .idle))
        continuation.yield(.finished(result))
    }

    private func show(_ id: String, _ reply: Reply) {
        let gap: Duration = ProcessInfo.processInfo.isLowPowerModeEnabled ? .milliseconds(66) : .milliseconds(33)
        let now = ContinuousClock.now
        let send = state.withLock { s -> Bool in
            if reply.end != nil || s.last.map({ now - $0 >= gap }) ?? true {
                s.last = now; s.pending = nil
                s.trailing?.cancel(); s.trailing = nil
                return true
            }
            s.pending = (id, reply)
            if s.trailing == nil, let last = s.last { s.trailing = Task { [self] in try? await Task.sleep(for: gap - (now - last)); if !Task.isCancelled { flush() } } }
            return false
        }
        if send { continuation.yield(.reply(id: id, reply)) }
    }

    private func flush() {
        let item = state.withLock { s -> (id: String, reply: Reply)? in
            s.trailing = nil
            defer { s.pending = nil }
            if s.pending != nil { s.last = .now }
            return s.pending
        }
        if let item { continuation.yield(.reply(id: item.id, item.reply)) }
    }

    /// Passes on what the throttle is holding, before the update that follows it, so the order of a turn never inverts.
    private func settle() {
        let item = state.withLock { s -> (id: String, reply: Reply)? in
            s.trailing?.cancel(); s.trailing = nil; s.last = nil
            defer { s.pending = nil }
            return s.pending
        }
        if let item { continuation.yield(.reply(id: item.id, item.reply)) }
    }}
