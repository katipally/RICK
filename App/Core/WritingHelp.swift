import AppKit
import CoreGraphics
import FoundationModels
import RChat
import RComputer
import RHome

/// Why a writing helper could not do its job, in words for the person.
enum WritingError: LocalizedError, Equatable {
    case noAccessibility, noField, secureField, sensitiveApp(String), noSelection, selectionTooLong(Int)
    case noModel, modelBusy, noContext(seesImages: Bool), modelFailed(String), nothingWritten, changedTooMuch

    var errorDescription: String? {
        switch self {
        case .noAccessibility: String(localized: "Accessibility is off, so Rick cannot work in other apps. Turn it on in Privacy.")
        case .noField: String(localized: "No text field is focused. Click where the reply goes first.")
        case .secureField: String(localized: "Rick never writes into a password field.")
        case .sensitiveApp(let name): String(localized: "Rick stays out of \(name).")
        case .noSelection: String(localized: "Nothing is selected. Select the text to proofread first.")
        case .selectionTooLong(let limit): String(localized: "That selection is too long. Select up to \(limit) characters.")
        case .noModel: String(localized: "No model is selected. Pick one in Settings.")
        case .modelBusy: String(localized: "The selected model cannot answer right now.")
        case .noContext(let seesImages):
            seesImages ? String(localized: "Rick could not read this window. Check Accessibility and Screen Recording in Privacy.")
                : String(localized: "Rick could not read any text in this window, and the selected model cannot see images.")
        case .modelFailed(let reason): String(localized: "The model could not answer: \(reason)")
        case .nothingWritten: String(localized: "The model wrote nothing.")
        case .changedTooMuch: String(localized: "The model changed too much, so nothing was replaced.")
        }
    }
}

/// The writing helpers that work in the app the person is using: draft a reply into the focused field, and proofread the selection.
/// Each makes one call to the selected model, and says what happened in the pill. Rick only types text in; it never sends, and the person does.
@MainActor
final class WritingHelp {
    private let core: RickCore
    private let voice: VoiceController
    private var task: Task<Void, Never>?

    init(core: RickCore, voice: VoiceController) { self.core = core; self.voice = voice }

    func reply() { start(String(localized: "Drafting a reply")) { try await self.draftReply() } }

    func proofread() { start(String(localized: "Proofreading")) { try await self.proofreadSelection() } }

    func cancel() { task?.cancel() }

    /// One job at a time. The pill shows `working` until the job ends, then its answer or the reason it failed.
    private func start(_ working: String, _ job: @escaping @MainActor () async throws -> String) {
        guard task == nil else { return }
        task = Task { [weak self] in
            guard let self else { return }
            let progress = Task { while !Task.isCancelled { self.say(working); try? await Task.sleep(for: .seconds(2)) } }
            defer { progress.cancel(); task = nil }
            do { say(try await job()) }
            catch is CancellationError {}
            catch { say(error.localizedDescription) }
        }
    }

    /// A notice never replaces a hold to talk that is under way.
    private func say(_ line: String) { if voice.phase == .idle || voice.phase == .notice { voice.show(line) } }

    // MARK: Reply

    private func draftReply() async throws -> String {
        let (field, backend) = try await target(missingField: .noField)
        guard ReplyDraft.isTextField(field.role) else { throw WritingError.noField }
        let style = await WritingStyle.profile(in: core.toolSystem.memory)
        let context = try await ReplyDraft.context(of: field, seesImages: backend.supportsImages, maxPixels: ImageBudget.maxPixels(contextSize: backend.contextSize),
                                                   readText: { await WindowText.read(of: $0) }, capture: { await ReplyDraft.screenshot(maxPixels: $0, backend: backend) })
        let text = try await ReplyDraft.reply(for: context, style: style) { try await Self.ask(backend, instructions: $0, prompt: $1, image: $2, tokens: ReplyDraft.replyTokens) }
        try Task.checkCancellation()
        if case .inserted = await Self.place(text, into: field, verifyOnlyNative: true, using: DictationController.ladder) { return String(localized: "The draft is in. Read it, then send it yourself.") }
        Self.copy(text)
        return String(localized: "Rick could not finish typing into \(field.appName). The whole draft is copied.")
    }

    // MARK: Proofread

    private func proofreadSelection() async throws -> String {
        let (field, backend) = try await target(missingField: .noSelection)
        guard let selection = await Proofread.selection(of: field) else { throw WritingError.noSelection }
        let limit = Proofread.limit(contextSize: backend.contextSize)
        guard selection.count <= limit else { throw WritingError.selectionTooLong(limit) }
        let reply = try await Self.ask(backend, instructions: Proofread.instructions, prompt: Proofread.prompt(selection), image: nil, tokens: Proofread.tokens(for: selection))
        let fixed = try Proofread.corrected(reply, from: selection)
        guard fixed != selection else { return String(localized: "No mistakes found.") }
        try Task.checkCancellation()
        if case .inserted(after: _?) = await Self.place(fixed, into: field, verifyOnlyNative: false, using: { _ in [AccessibilityInserter()] }) {
            return String(localized: "Fixed. Only spelling, grammar and punctuation changed.")
        }
        Self.copy(fixed)
        return String(localized: "Rick could not replace the selection. The corrected text is copied, so paste it over the selection.")
    }

    // MARK: Shared

    /// The focused field of the app in use and the model that will answer, or the reason there is none. Looked at in the order the person can fix them.
    private func target(missingField: WritingError) async throws -> (FocusedField, LocalBackend) {
        guard ComputerPermissions.cached.accessibility else { throw WritingError.noAccessibility }
        guard core.selectedModel != nil else { throw WritingError.noModel }
        guard let backend = await SideModel.backend() else { throw WritingError.modelBusy }
        guard let field = await FocusedField.current(pid: FrontSnapshot.frontPID), field.element != nil else { throw missingField }
        guard !field.isSecure else { throw WritingError.secureField }
        guard !SensitiveApps.covers(bundleID: field.bundleID, name: field.appName, extra: core.settingsFile.value.sensitiveApps) else { throw WritingError.sensitiveApp(field.appName) }
        return (field, backend)
    }

    /// One call to the selected model, with `image` attached when there is one. A failure is typed, and the on-device gate hears of it.
    static func ask(_ backend: LocalBackend, instructions: String, prompt: String, image: CGImage?, tokens: Int) async throws -> String {
        let session = LanguageModelSession(model: backend.model, instructions: instructions)
        let options = backend.options(maximumResponseTokens: tokens)
        do {
            guard let image else { return try await session.respond(to: prompt, options: options).content }
            return try await session.respond(to: Prompt {
                prompt
                FoundationModels.Attachment(image)
            }, options: options).content
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            SideModel.failed(error, on: backend)
            throw WritingError.modelFailed(error.localizedDescription)
        }
    }

    /// Puts `text` in the field through the insert ladder and reads the field back, as dictation does. No way in it presses Return.
    /// A field is read back when it is a plain Cocoa one, or, with `verifyOnlyNative` off, whenever its text can be read.
    static func place(_ text: String, into field: FocusedField, verifyOnlyNative: Bool, using ways: @MainActor (Bool) -> [any TextInserter]) async -> Insertion {
        let before = await field.value()
        let native = await bounded(by: DictationController.lookupTimeout, fallback: false, { field.insertsNatively })
        return await DictationController.insert(text, into: field, before: before, verify: before != nil && (native || !verifyOnlyNative), using: ways(native))
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
