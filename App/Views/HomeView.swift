import AppKit
import os
import RBrowser
import RChat
import RComputer
import RStore
import SwiftUI

/// Home's follow and browse state, which the tray also reads. The notch's view model owns it, so it follows the tab rather than the view,
/// and the one stored copy of the panel's extra height is the model's.
@MainActor @Observable
final class HomeUIState {
    /// User browsing pauses automatic following, including during a response.
    private(set) var scrolledUp = false
    /// How far the current turn sits below the top of the transcript, as last measured.
    @ObservationIgnored private(set) var aboveHeight: CGFloat = 0
    /// What the transcript holds beyond its viewport while the panel is at its resting height; the panel never grows by more, so it cannot open a gap below the last message.
    @ObservationIgnored private(set) var scrollable: CGFloat = .infinity
    /// First message of the turn the expanded panel keeps showing as its latest, so a prompt that arrives from the phone appends to it instead of reshaping the panel.
    private(set) var heldTurn: String?
    @ObservationIgnored private weak var host: NotchViewModel?

    init(host: NotchViewModel? = nil) { self.host = host }

    func attach(to host: NotchViewModel) { self.host = host }

    /// Panel height added while browsing earlier messages; zero when following the latest.
    var historyExtra: CGFloat { host?.homeHistoryExtra ?? 0 }

    func followLatest() { heldTurn = nil; scrolledUp = false; host?.setHomeHistoryExtra(0) }

    func hold(turn id: String) { heldTurn = id }

    func setBrowsing(_ browsing: Bool) {
        guard scrolledUp != browsing else { return }
        scrolledUp = browsing
    }

    /// The panel grows by the height above the current turn, which is quantized so lazy row sizing does not retarget the spring per frame.
    func measured(above height: CGFloat) {
        aboveHeight = height
        if historyExtra > 0 { host?.setHomeHistoryExtra(extra) }
    }

    func viewed(scrollable length: CGFloat) { if historyExtra == 0 { scrollable = max(0, length) } }

    private var extra: CGFloat { min(aboveHeight, scrollable) }

    /// The first scroll away from the bottom grows the panel by everything above the current turn. Later gestures leave its size alone, so scrolling never resizes under the finger.
    func browsedAway() {
        if historyExtra == 0 { host?.setHomeHistoryExtra(extra) }
    }
}

/// Where the latest turn starts in the transcript: the newest user message, which the compact panel shows above Rick's reply.
/// Everything before it stays in the scroll view above, so the turn fills the view at the latest and scrolling up shows the full history.
enum LatestReply {
    /// Tool steps a reply finished before it stopped, which its note counts.
    static func steps(in parts: [ReplyPart]) -> Int {
        parts.finishedSteps
    }

    static func start(in messages: [DisplayMessage]) -> Int {
        messages.lastIndex { $0.role == .user } ?? 0
    }
}

/// What the geometry and scroll handlers learn and only other handlers read. A reference that the body never reads, so a handler writing it does not redraw
/// the view in the pass that produced the value, which would lay the transcript out a second time in the same frame.
private final class Readings {
    var turn = CGSize.zero
    var accessories: CGFloat = 0
    var userScrolling = false
    var atBottom = true
    var reportTask: Task<Void, Never>?
    let steadyTurn = SteadyLength()
    let steadyAbove = SteadyLength()
    /// A new turn's jump to the latest reply waits until the transcript is seen: out of sight its lazy rows are still being sized, and scrolling to a row that keeps moving makes the scroll and geometry handlers cycle.
    var jumpPending = false
    /// Set by the jump to the latest reply until the transcript's length has stopped changing: the rows above are still sized lazily when the jump lands, so the length can grow afterwards and leave the offset on rows that are not laid out.
    var pinned = false
    var repinTask: Task<Void, Never>?
    var landingTask: Task<Void, Never>?
    /// The landing check a viewport edge change asks for, run after the layout pass: it may scroll, and a scroll made inside the pass moves the edge again in the same frame.
    var edgeTask: Task<Void, Never>?
    var flashTask: Task<Void, Never>?
    /// How tall the transcript's viewport was at the panel's resting height, which the filler under the turn keeps while the panel grows to browse, so growing changes no row's place.
    var restingLength: CGFloat = 0
    /// The viewport's bottom edge in the transcript's own coordinates, as last seen while the panel was open.
    var bottomEdge: CGFloat = 0
    /// The transcript's length when `bottomEdge` was seen.
    var contentEnd: CGFloat = 0
    var atContentEnd: Bool { bottomEdge > 0 && contentEnd - bottomEdge <= 1 }
    /// Scrolls to the latest turn spent since the viewport last showed it, so a transcript that cannot be settled stops being chased and shows the pill instead.
    var heals = 0
    /// The pill is up because the viewport sits above the latest turn although nobody scrolled there.
    var lost = false

    private struct RunKey: Equatable { let count: Int; let first: String?; let last: String? }
    private var runKey: RunKey?
    private var joinedRuns = Set<String>()

    /// The person's messages that another of theirs follows directly from the same place (the notch or the phone), which end no run: their bubbles have no tail and sit close to the next.
    /// Rows keep their roles, so the set changes only when the list gains, loses or reorders rows; it is rebuilt then in O(n) and read per row in O(1), not rebuilt on every streamed token.
    func joined(in all: [DisplayMessage]) -> Set<String> {
        let key = RunKey(count: all.count, first: all.first?.id, last: all.last?.id)
        if key != runKey {
            runKey = key
            joinedRuns = Set(zip(all, all.dropFirst()).compactMap { $0.role == .user && $1.role == .user && $0.via == $1.via ? $0.id : nil })
        }
        return joinedRuns
    }
}

/// MarkdownUI lays out each new block twice a millisecond apart, and the lazy rows above the turn correct their estimates the same way, so a measured length can flip
/// between two values (834, 836, 834, 836), which SwiftUI reports as a geometry action cycling between duplicate values. A length that returns to the one before the last,
/// within `tolerance`, is that wobble: the length held stays, and `latest` is still the last one measured. Real growth and shrinking move by more than that or do not return.
private final class SteadyLength: Sendable {
    private let seen = OSAllocatedUnfairLock(initialState: (held: CGFloat.zero, before: CGFloat.zero, latest: CGFloat.zero))

    var latest: CGFloat { seen.withLock { $0.latest } }

    func reset() { seen.withLock { $0 = (.zero, .zero, $0.latest) } }

    func callAsFunction(_ length: CGFloat, within tolerance: CGFloat = .infinity) -> CGFloat {
        seen.withLock { seen in
            seen.latest = length
            if length == seen.held { return length }
            if length == seen.before, abs(length - seen.held) <= tolerance { return seen.held }
            (seen.before, seen.held) = (seen.held, length)
            return length
        }
    }
}

struct HomeView: View {
    @Bindable var chat: ChatStore
    let ui: HomeUIState
    /// Told the size the transcript wants so the notch grows to fit it,
    /// capped by the view model. Only the current exchange determines its size;
    /// earlier exchanges remain above it in the scroll view.
    /// A reference, not closures, so a notch redraw that changes nothing here leaves Home alone.
    let vm: NotchViewModel
    /// Bumped by the "Latest" pill to jump the transcript back to the newest row.
    var scrollToLatestTick: Int = 0

    @AppStorage(TurnDetail.key) private var showDetails = false
    @Environment(\.displayScale) private var displayScale
    @State private var isDropTargeted = false
    @State private var position = ScrollPosition(edge: .top)
    @State private var readings = Readings()
    @State private var flashed: String?
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let bodyLine = NSFont.rickBody.ascender - NSFont.rickBody.descender + NSFont.rickBody.leading

    /// Delivered after the layout passes of this turn, so the panel follows the settled height instead of a pass whose
    /// block margins are not resolved yet (a dip and a rebound within 2 ms on every snapshot of a list or code block).
    private func reportBodySize() {
        readings.reportTask?.cancel()
        readings.reportTask = Task {
            await Task.yield()
            guard !Task.isCancelled, readings.turn.height > 0 || chat.messages.isEmpty else { return }
            let content = chat.messages.isEmpty ? NotchMetrics.greetingHeight : readings.steadyTurn.latest
            vm.fitHomeBody(CGSize(width: chat.messages.isEmpty ? 0 : readings.turn.width, height: content + readings.accessories + 16), scale: displayScale, animated: !hidden, minStep: chat.phase == .responding ? Self.bodyLine : 0)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            transcript
            // Transient composing accessories (pending attachments + the single
            // error surface). The composer itself is the floating glass tray
            // below the notch; these stay in the body so they ride the answer.
            HomeAccessories(chat: chat, vm: vm, showDetails: showDetails).equatable()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    readings.accessories = height
                    reportBodySize()
                }
        }
        .dropDestination(for: DropIntake.Item.self) { items, _ in
            chat.attach(items: items)
            return !items.isEmpty
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
                    .strokeBorder(Color.rickTextTertiary, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .padding(RickSpacing.xs)
                    .overlay(Text("Drop to attach").font(.rickRow).foregroundStyle(Color.rickTextSecondary))
                    .transition(.opacity)
            }
        }
        .rickAnimation(RickMotion.content, value: isDropTargeted)
        // Keep parent tab/open animations out of transcript layout and offsets. Only the local micro toggles pass.
        .transaction { if $0.animation != RickMotion.micro { $0.animation = nil } }
    }

    /// Earlier turns stay above a viewport-sized latest turn, the newest user message and Rick's reply. The trailing
    /// space lets even a short answer align at the top without history
    /// sliding back into view when the response finishes. While the view sits at
    /// the bottom, growth keeps it there; scrolling up pauses that.
    private var transcript: some View {
        let messages = chat.messages
        let lastUserID = messages.last(where: { $0.role == .user })?.id
        let split = ui.heldTurn.flatMap { held in messages.firstIndex { $0.id == held } } ?? LatestReply.start(in: messages)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if messages.isEmpty {
                    GreetingView()
                        // Fills exactly what the stack's padding leaves, so an idle greeting never scrolls.
                        .containerRelativeFrame(.vertical) { length, _ in max(0, length - RickSpacing.xxs - RickSpacing.md) }
                        .frame(maxWidth: .infinity)
                        .measuringAbove(hidden: hidden, steady: readings.steadyAbove, report: ui.measured(above:))
                } else {
                    if chat.hasEarlier {
                        Button("Show earlier messages", action: showEarlier)
                            .buttonStyle(.rick(.ghost, size: .compact))
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, RickSpacing.md)
                    }
                    if split > 0 {
                        // Lazy, so opening a long chat measures the rows near the latest reply and not the whole history.
                        LazyVStack(alignment: .leading, spacing: RickSpacing.md) {
                            messageRows(messages[..<split])
                        }
                        .padding(.bottom, RickSpacing.md)
                    }
                    ZStack(alignment: .topLeading) {
                        // Browsing grows the viewport, and the filler keeps the length it had at rest, so the panel's growth never changes what the rows lay out in.
                        Color.clear.containerRelativeFrame(.vertical) { [readings = self.readings, browsing = ui.historyExtra > 0] length, _ in
                            if !browsing { readings.restingLength = length }
                            return max(0, readings.restingLength - RickSpacing.xxs - RickSpacing.md)
                        }
                        NaturalWidth {
                            VStack(alignment: .leading, spacing: RickSpacing.md) {
                                messageRows(messages[split...], newestUser: lastUserID)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            // The root clears animations so streaming text and panel resizes never animate the transcript; a new question alone is let in.
                            .rickAnimation(.snap, value: lastUserID)
                        }
                        // Measure the exchange BEFORE adding trailing space. History
                        // and the viewport filler must never drive panel height.
                        .onGeometryChange(for: CGSize.self) { [steady = readings.steadyTurn, tolerance = 3 * (NSFont.rickBody.ascender - NSFont.rickBody.descender + NSFont.rickBody.leading)] in
                            CGSize(width: $0.size.width.rounded(.up), height: steady($0.size.height.rounded(.up), within: tolerance))
                        } action: { size in
                            readings.turn = size
                            reportBodySize()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .measuringAbove(hidden: hidden, steady: readings.steadyAbove, report: ui.measured(above:))
                    .id("current-turn")
                }
            }
            .coordinateSpace(.named(turnsSpace))
            .scrollTargetLayout()
            .padding(.top, RickSpacing.xxs)
            .padding(.bottom, RickSpacing.md)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.top, for: .initialOffset)
        // Browsing releases the anchor: the panel grows to show history, and a bottom anchor would snap the view back down with it.
        .defaultScrollAnchor(ui.scrolledUp ? nil : .bottom, for: .sizeChanges)
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.automatic)
        .rickScrollEdges()
        .onChange(of: lastUserID, initial: true) { old, new in
            let newest = messages.last { $0.role == .user }
            // A prompt from the phone lands in a panel the reader expanded without taking it back; from here, or into a compact panel, it shows as the latest turn.
            if old != new, newest?.via == .phone, ui.historyExtra > 0 {
                if let held = ui.heldTurn ?? messages.last(where: { $0.role == .user && $0.id != new })?.id { ui.hold(turn: held) }
                reportBodySize()
                return
            }
            ui.followLatest()
            reportBodySize()
            readings.jumpPending = true
            if !hidden { jumpToLatest() }
        }
        .onChange(of: hidden) { _, hidden in
            guard !hidden else { return }
            readings.heals = 0
            if readings.jumpPending { jumpToLatest() } else if !ui.scrolledUp {
                position.scrollTo(edge: .bottom)
                // The reply caught up while hidden lands right after this scroll, and lazy rows above resize under it: settle once the length rests, as after a jump.
                readings.pinned = true
                repinWhenSteady()
            }
            readings.landingTask?.cancel()
            readings.landingTask = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { checkLanding() }
            }
        }
        .onChange(of: chat.phase == .responding) { reportBodySize() }
        .onScrollPhaseChange { _, phase in
            let wasUserScrolling = readings.userScrolling
            readings.userScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
            if readings.userScrolling {
                readings.pinned = false
                // Pause as soon as a gesture starts, before geometry changes.
                // A response arriving in that same frame must not steal it.
                ui.setBrowsing(true)
            } else if phase == .idle && wasUserScrolling {
                ui.setBrowsing(!readings.atBottom)
            } else if phase == .idle && readings.atContentEnd {
                ui.setBrowsing(false)
            }
        }
        // Out of sight the rows are still being resized by a send, and following every pass only makes the handlers cycle.
        .onScrollGeometryChange(for: Bool.self) { [hidden] geo in
            let bottom = geo.contentOffset.y + geo.containerSize.height
            return hidden || bottom >= geo.contentSize.height - 20
        } action: { _, atBottom in
            readings.atBottom = atBottom
            if readings.userScrolling {
                ui.setBrowsing(!atBottom)
                if !atBottom { ui.browsedAway() }
            }
        }
        .onScrollGeometryChange(for: CGFloat.self) { ($0.contentSize.height - $0.containerSize.height).rounded() } action: { _, length in
            ui.viewed(scrollable: length)
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height.rounded() } action: { _, _ in
            repinWhenSteady()
        }
        // Where the viewport's bottom sits against the latest turn's top is the one fact that says the latest turn is on screen, so the pill follows it and not only the gestures.
        .onScrollGeometryChange(for: CGSize.self) { [hidden] geo in
            hidden ? .zero : CGSize(width: (geo.contentOffset.y + geo.containerSize.height).rounded(), height: geo.contentSize.height.rounded())
        } action: { _, edge in
            readings.bottomEdge = edge.width
            readings.contentEnd = edge.height
            // A gesture that ends in a bounce reaches no user idle phase, so being back at the end is what clears browsing.
            if !readings.userScrolling, readings.atContentEnd { ui.setBrowsing(false) }
            readings.edgeTask?.cancel()
            readings.edgeTask = Task {
                await Task.yield()
                if !Task.isCancelled { checkLanding() }
            }
        }
        .onChange(of: scrollToLatestTick) { _, _ in
            readings.lost = false
            readings.heals = 0
            ui.followLatest()
            position.scrollTo(edge: .bottom)
        }
    }

    @ViewBuilder
    private func messageRows(_ messages: ArraySlice<DisplayMessage>, newestUser: String? = nil) -> some View {
        let latestID = chat.latestAssistant?.id
        let idle = chat.phase == .idle
        let all = chat.messages
        let joined = readings.joined(in: all)
        let browser = chat.core.browser
        // The newest reply that browsed carries the browser card while a page is open. O(messages x parts) in the worst case, and only while a page is open.
        let browsedAt = browser?.activity == nil ? nil : all.lastIndex { $0.role == .assistant && $0.reply.parts.contains { if case .tool(let step) = $0 { step.name == "browse" } else { false } } }
        let browsed = browsedAt.map { all[$0].id }
        let request = browsedAt.flatMap { at in all[..<at].last { $0.role == .user }?.text.split(whereSeparator: \.isNewline).first.map(String.init) }
        ForEach(messages) { message in
            let runs = joined.contains(message.id)
            MessageRow(message: message,
                       onRetry: idle && message.role == .assistant && !message.isNote && !message.isStreaming
                           ? { message.id == latestID && chat.canRetry ? chat.retryLast() : chat.retry(reply: message.id) } : nil,
                       onEdit: idle && message.role == .user && !message.segments.isEmpty ? { chat.edit(message.id) } : nil,
                       onReplay: idle && message.role == .user ? { chat.replay(from: message.id) } : nil,
                       onDelete: idle ? { chat.pendingDelete = message.id } : nil,
                       onQuickReply: idle && message.id == latestID && !message.quickReplies.isEmpty ? { chat.sendWidgetPress($0) } : nil,
                       onContinue: message.id == latestID && chat.endedAtBudget && chat.phase == .idle ? { chat.continueAfterBudget() } : nil,
                       onWidgetPress: { chat.sendWidgetPress($0) },
                       onPaste: { if let text = NSPasteboard.general.string(forType: .string) { chat.appendText(text) } },
                       onReact: { chat.setReaction(messageID: message.id, emoji: $0) },
                       onReply: { chat.replyTarget = message.id },
                       onRate: { chat.rate(messageID: message.id, value: $0, reason: $1) },
                       onJump: jump(to:),
                       onWatchBrowser: { chat.core.showBrowser() },
                       flash: message.id == flashed,
                       endsRun: !runs)
                .equatable()
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, (runs ? RickSpacing.hair : RickSpacing.sm) - RickSpacing.md)
                .id(message.id)
                .transition(message.id == newestUser ? (reduceMotion ? .opacity : .opacity.combined(with: .offset(y: RickSpacing.sm))) : .identity)
            if message.id == browsed, let browser {
                BrowserCard(browser: browser, working: message.isStreaming) { chat.core.showBrowser(from: request) }
            }
        }
    }

    /// Takes the transcript to a message a reply quoted and lights it for `Self.flashHold`. Nothing happens when that message is not loaded.
    private func jump(to id: String) {
        guard chat.messages.contains(where: { $0.id == id }) else { return }
        ui.setBrowsing(true)
        ui.browsedAway()
        position.scrollTo(id: id, anchor: .center)
        flashed = id
        readings.flashTask?.cancel()
        readings.flashTask = Task {
            try? await Task.sleep(for: Self.flashHold)
            if !Task.isCancelled { flashed = nil }
        }
    }

    private static let flashHold = Duration.milliseconds(600)

    /// The row that was first stays where the person is reading: once the older page lands above it, the transcript scrolls back to it.
    private func showEarlier() {
        let anchor = chat.messages.first?.id
        Task {
            await chat.showEarlier()
            if let anchor { position.scrollTo(id: anchor, anchor: .top) }
        }
    }

    private func jumpToLatest() {
        guard readings.jumpPending else { return }
        readings.jumpPending = false
        position.scrollTo(id: "current-turn", anchor: .top)
        readings.pinned = true
    }

    private func settleOnLatest() {
        // A reply still arriving is followed, so a turn taller than the view must not be sent back to its top.
        if chat.messages.last?.isStreaming == true { position.scrollTo(edge: .bottom) } else { position.scrollTo(id: "current-turn", anchor: .top) }
    }

    /// The viewport ends above the latest turn although the reader did not scroll there: lazy rows above resized after a jump or a reveal and left the offset in the history.
    /// Following readers are taken back up to `Self.maxHeals` times, then the pill shows; a reader browsing, or a panel grown to browse, is left where they are.
    private func checkLanding() {
        guard !hidden, readings.bottomEdge > 0, !readings.userScrolling, !chat.messages.isEmpty else { return }
        let lost = readings.bottomEdge <= ui.aboveHeight
        if readings.lost {
            if !lost { readings.lost = false; readings.heals = 0; ui.setBrowsing(false) }
            return
        }
        guard !ui.scrolledUp, ui.historyExtra == 0 else { return }
        guard lost else { readings.heals = 0; return }
        if readings.heals < Self.maxHeals {
            readings.heals += 1
            settleOnLatest()
        } else {
            readings.lost = true
            ui.setBrowsing(true)
        }
    }

    private static let maxHeals = 6

    private func repinWhenSteady() {
        guard readings.pinned else { return }
        readings.repinTask?.cancel()
        readings.repinTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, readings.pinned else { return }
            readings.pinned = false
            settleOnLatest()
        }
    }
}

/// Transient composing accessories shown at the bottom of the body: pending
/// attachments + the single error surface. The composer itself is the
/// floating glass tray below the notch; these ride the answer so drag-drop
/// and errors stay visually attached to the conversation.
/// Its own view over references and a flag, so a streamed flush of the transcript leaves it alone.
private struct HomeAccessories: View, Equatable {
    let chat: ChatStore
    let vm: NotchViewModel
    let showDetails: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.chat === rhs.chat && lhs.vm === rhs.vm && lhs.showDetails == rhs.showDetails }

    var body: some View {
        // The trim notice is a detail; retry and deferred notices are live status and always show.
        let notice = chat.contextNotice.flatMap { showDetails || $0 != ChatEngine.contextTrimmedNotice ? $0 : nil }
        let background = chat.core.backgroundTasks
        // With no model that can answer, the composer is off and this banner says why and where to fix it.
        let blocker = chat.errorText == nil ? chat.core.modelBlocker : nil
        let drawn = Board.shared.ink.count > 0
        let replying = chat.replyingTo
        let deleting = chat.pendingDelete.flatMap { id in chat.messages.lastIndex { $0.id == id } }
        let hasContent = replying != nil || chat.editing != nil || deleting != nil || chat.errorText != nil || blocker != nil || notice != nil || drawn || chat.phase == .responding || !chat.suggester.suggestions.isEmpty || !background.shown(in: chat.activeSegmentID).isEmpty
        VStack(spacing: RickSpacing.sm) {
            BackgroundTasksStrip(tasks: background, chat: chat.activeSegmentID, onOpen: { id in
                vm.activityRequested = true
                vm.taskFocus = id
                vm.select(.activity)
            })
            if let notice {
                Label(notice, systemImage: "info.circle")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if drawn {
                Button { Board.shared.clearInk() } label: { Label("Clear drawings", systemImage: "pencil.slash") }
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .font(.rickCaption.weight(.semibold))
                    .foregroundStyle(Color.rickTextSecondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityHint("Removes the marks Rick drew on your screen")
            }
            if let replying {
                ReplyChip(message: replying) { chat.replyTarget = nil }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            if chat.editing != nil, chat.phase == .idle { EditingNote(cancel: chat.cancelEdit).transition(.opacity.combined(with: .move(edge: .bottom))) }
            if let deleting, let id = chat.pendingDelete {
                DeleteFromNote(count: chat.messages.count - deleting, confirm: { chat.deleteFrom(id) }, cancel: { chat.pendingDelete = nil })
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            if chat.phase == .responding { SteerRow(chat: chat, vm: vm) }
            MemorySuggestionChips(suggester: chat.suggester)
            if let error = chat.errorText ?? blocker?.message {
                ErrorBanner(error: error, failure: chat.errorFailure ?? blocker, chat: chat, openSettings: { vm.select(.settings) })
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(.top, hasContent ? RickSpacing.sm : 0)
        .rickAnimation(RickMotion.content, value: chat.errorText)
        .rickAnimation(RickMotion.content, value: drawn)
        .rickAnimation(RickMotion.content, value: replying?.id)
        .rickAnimation(RickMotion.content, value: chat.editing)
        .rickAnimation(RickMotion.content, value: chat.pendingDelete)
        .holdsNotchOpen(chat.pendingDelete != nil)
    }
}

/// Above the composer while a message is being edited: sending replaces that message and everything after it.
private struct EditingNote: View {
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: RickSpacing.sm) {
            Label("Editing a message. Sending it replaces what followed.", systemImage: "pencil")
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Cancel", action: cancel)
                .buttonStyle(.rick(.ghost, size: .bare))
                .font(.rickCaption.weight(.semibold))
        }
    }
}

/// Asks before a message and everything after it is deleted, here and in iCloud. In the panel itself, since a system dialog would close the notch.
private struct DeleteFromNote: View {
    let count: Int
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: RickSpacing.sm) {
            Label(count == 1 ? "Delete this message?" : "Delete this message and the \(count - 1) after it?", systemImage: "trash")
                .font(.rickFootnote)
                .foregroundStyle(Color.rickError)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Cancel", action: cancel)
                .buttonStyle(.rick(.ghost, size: .bare))
                .font(.rickCaption.weight(.semibold))
            Button("Delete", action: confirm)
                .buttonStyle(.rick(.ghost, size: .bare))
                .font(.rickCaption.weight(.semibold))
                .foregroundStyle(Color.rickError)
        }
    }
}

/// The single error surface: message + dismiss, Copy details, and the buttons its failure asks for (Retry, Open Settings), above the composer.
/// An error that is not a model failure keeps Retry when the newest reply failed. The message shows two lines; a click (or the tooltip) gives the rest.
private struct ErrorBanner: View {
    let error: String
    let failure: ModelFailure?
    let chat: ChatStore
    let openSettings: () -> Void
    @State private var expanded = false
    @State private var copied = false
    @State private var maxTextHeight: CGFloat = .infinity
    /// The most of the panel's height an expanded message takes before it scrolls.
    private static let expandedShare: CGFloat = 0.4
    /// No network is a warning, as in the closed pill: Rick is fine and on-device work carries on, only the model waits for the connection.
    private var offline: Bool { failure?.kind == .offline }
    private var tone: RickTone { offline ? .warning : .error }

    var body: some View {
        HStack(spacing: RickSpacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xs) {
                Image(systemName: offline ? "wifi.slash" : "exclamationmark.triangle.fill").symbolRenderingMode(.hierarchical).accessibilityHidden(true)
                if expanded {
                    ScrollView {
                        Text(error).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxHeight: maxTextHeight)
                    .background {
                        Color.clear.containerRelativeFrame(.vertical) { length, _ in length * Self.expandedShare }
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { maxTextHeight = $0 }
                    }
                } else {
                    Text(error).lineLimit(2).textSelection(.enabled)
                }
            }
            .font(.rickCaption)
            .foregroundStyle(tone.color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { expanded.toggle() }
            .help(error)
            Button(copied ? LocalizedStringKey("Copied") : "Copy details") { copy() }
                .buttonStyle(.rick(.ghost, size: .bare))
                .font(.rickCaption.weight(.semibold))
                .foregroundStyle(Color.rickTextSecondary)
                .lineLimit(1)
                .accessibilityHint("Copies the error and its technical details to the clipboard")
            let actions = failure?.actions
            if actions?.contains(.openSettings) == true {
                Button("Open Settings", action: openSettings)
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .font(.rickCaption.weight(.semibold))
                    .foregroundStyle(Color.rickTextPrimary)
            }
            if chat.canRetry && (actions?.contains(.retry) ?? chat.showsFailure) {
                Button("Retry") { chat.retryLast() }
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .font(.rickCaption.weight(.semibold))
                    .foregroundStyle(Color.rickTextPrimary)
            }
            RickCloseButton(Text("Dismiss error")) { chat.errorText = nil }
                .help("Dismiss error")
                .foregroundStyle(Color.rickTextTertiary)
        }
        .padding(.horizontal, RickSpacing.md)
        .padding(.vertical, RickSpacing.sm)
        .background(RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous).fill(tone.color.opacity(RickOpacity.wash)))
        .rickAnimation(.reveal, value: expanded)
        .onChange(of: error) { expanded = false }
    }

    private func copy() {
        chat.copyErrorDetails()
        copied = true
        AccessibilityNotification.Announcement(String(localized: "Copied")).post()
        Task {
            try? await Task.sleep(for: .seconds(RickTiming.copiedHold))
            copied = false
        }
    }
}

/// Idle state: a personal greeting.
private struct GreetingView: View {
    @Environment(\.rickContentHidden) private var hidden
    private func greeting(at date: Date) -> String {
        let hour = Calendar.current.component(.hour, from: date)
        let name = NSFullUserName().components(separatedBy: " ").first ?? ""
        return switch (hour, name.isEmpty) {
        case (0..<5, true): String(localized: "Good night.")
        case (0..<5, false): String(localized: "Good night, \(name).")
        case (5..<12, true): String(localized: "Good morning.")
        case (5..<12, false): String(localized: "Good morning, \(name).")
        case (12..<17, true): String(localized: "Good afternoon.")
        case (12..<17, false): String(localized: "Good afternoon, \(name).")
        case (_, true): String(localized: "Good evening.")
        case (_, false): String(localized: "Good evening, \(name).")
        }
    }

    private func stamp(at date: Date) -> some View {
        Text(greeting(at: date))
            .font(.rickGreeting)
            .foregroundStyle(Color.rickTextPrimary)
    }

    var body: some View {
        VStack(spacing: RickSpacing.sm) {
            Spacer()
            if hidden { stamp(at: .now) } else { TimelineView(.everyMinute) { stamp(at: $0.date) } }
            Spacer()
        }
        .multilineTextAlignment(.center)
        .opacity(hidden ? 0 : 1)
        .rickAnimation(.reveal, value: hidden)
    }
}

struct MessageRow: View, @MainActor Equatable {
    let message: DisplayMessage
    /// "Try again": answers the exchange again, from this reply or this message of the person's. Set while the chat is idle.
    var onRetry: (() -> Void)? = nil
    /// Puts the person's message back in the draft to change and send again.
    var onEdit: (() -> Void)? = nil
    /// Answers the person's message again, after taking back what followed it.
    var onReplay: (() -> Void)? = nil
    /// Asks to delete this message and everything after it.
    var onDelete: (() -> Void)? = nil
    /// Sends one of the replies Rick suggested as the person's message. Set on the newest reply while the chat is idle.
    var onQuickReply: ((String) -> Bool)? = nil
    /// Continue after a token limit; only set on Home's last assistant row while it stopped at one.
    var onContinue: (() -> Void)? = nil
    /// Sends a card's button press as a message. Nil where the chat is only being read, which leaves the buttons off.
    var onWidgetPress: ((String) -> Bool)? = nil
    /// Puts the clipboard text in the composer. Nil where there is no composer, which leaves Paste off the menu.
    var onPaste: (() -> Void)? = nil
    /// Puts the emoji on this message as the person's reaction, or clears it with nil. Nil where the chat is only being read.
    var onReact: ((String?) -> Void)? = nil
    /// Makes this message the one the draft answers.
    var onReply: (() -> Void)? = nil
    /// Rates this reply, or clears the rating with nil; a reason goes with a thumbs down.
    var onRate: ((MessageRating.Value?, String?) -> Void)? = nil
    /// Takes the transcript to the message a reply quotes.
    var onJump: ((String) -> Void)? = nil
    /// Brings Rick's browser window forward, from a `browse` step. Nil where the chat is only being read.
    var onWatchBrowser: (() -> Void)? = nil
    /// Shows the highlight that follows a jump to this row.
    var flash = false
    /// The last bubble of a run of the person's messages, which carries the tail.
    var endsRun = true

    /// The closures act on the same chat every time, so only whether each is offered changes what is drawn.
    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message == rhs.message && (lhs.onRetry == nil) == (rhs.onRetry == nil) && (lhs.onContinue == nil) == (rhs.onContinue == nil)
            && (lhs.onEdit == nil) == (rhs.onEdit == nil) && (lhs.onReplay == nil) == (rhs.onReplay == nil) && (lhs.onDelete == nil) == (rhs.onDelete == nil) && (lhs.onQuickReply == nil) == (rhs.onQuickReply == nil)
            && (lhs.onWidgetPress == nil) == (rhs.onWidgetPress == nil) && (lhs.onPaste == nil) == (rhs.onPaste == nil)
            && (lhs.onReact == nil) == (rhs.onReact == nil) && (lhs.onReply == nil) == (rhs.onReply == nil) && (lhs.onRate == nil) == (rhs.onRate == nil)
            && (lhs.onJump == nil) == (rhs.onJump == nil) && (lhs.onWatchBrowser == nil) == (rhs.onWatchBrowser == nil)
            && lhs.flash == rhs.flash && lhs.endsRun == rhs.endsRun
    }

    @AppStorage(TurnDetail.key) private var showDetails = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.notchHost) private var host
    @State private var hovering = false
    @State private var reacting = false
    @State private var askingWhy = false
    /// Reasoning timing, measured live from this row's stream (nil for restored
    /// history, where the elapsed time can't be reconstructed).
    @State private var thinkingStartedAt: Date?
    @State private var thinkingDuration: TimeInterval?

    private func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.text, forType: .string)
    }

    /// Text and chips in the order written, as one run of text so they wrap together and select as one. Interpolation, not `+`, which is deprecated.
    private var userText: Text {
        let segments = message.bubbleSegments
        guard !segments.isEmpty else { return Text(verbatim: message.text) }
        return segments.reduce(Text(verbatim: "")) { text, segment in
            switch segment {
            case .text(let words): Text("\(text)\(words)")
            case .attachment(let attachment): Text("\(text)\(chip(attachment.image == nil ? "doc.text" : "photo", attachment.filename))")
            case .mention(let mention): Text("\(text)\(chip(mention.kind.symbol, mention.name))")
            }
        }
    }

    private func chip(_ symbol: String, _ label: String) -> Text {
        Text("\(Image(systemName: symbol)) \(label)").fontWeight(.semibold)
    }

    private var shownParts: Int { TurnDetail.shownParts(message.reply.parts, details: showDetails) }

    /// A finished reply of Rick's can be reacted to, answered and rated; a task note or a reply still streaming cannot.
    private var engages: Bool { !message.isNote && !message.isStreaming && message.hasText }

    private func react(_ emoji: String) {
        guard let onReact else { reacting = false; return }
        let clearing = message.reactions[.user] == emoji
        onReact(clearing ? nil : emoji)
        reacting = false
        AccessibilityNotification.Announcement(clearing ? String(localized: "Reaction removed") : String(localized: "You reacted \(emoji)")).post()
    }

    /// Choosing the rating already given clears it. A thumbs down asks for a reason once.
    private func rate(_ value: MessageRating.Value) {
        guard let onRate else { return }
        if message.rating?.value == value { onRate(nil, nil); askingWhy = false; return }
        onRate(value, nil)
        askingWhy = value == .down
    }

    private func explain(_ reason: String?) {
        askingWhy = false
        if let reason, !reason.isEmpty { onRate?(.down, reason) }
    }

    private var bubble: ChatBubbleShape { ChatBubbleShape(tail: endsRun) }

    private var flashFill: some View {
        RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous).fill(Color.rickAccent.opacity(flash ? RickOpacity.edge : 0))
    }

    @ViewBuilder private var footer: some View {
        if TurnDetail.showsEndNote(message.reply.end, shown: shownParts, details: showDetails) {
            switch message.reply.end {
            case .stopped:
                let steps = LatestReply.steps(in: message.reply.parts)
                if steps > 0 { ReplyNote("Stopped after \(steps) steps", symbol: "stop.circle") } else { ReplyNote("Interrupted", symbol: "stop.circle") }
            case .interrupted: ReplyNote("Interrupted before the reply finished", symbol: "stop.circle")
            case .cutOff: ReplyNote("Reply cut off at the length limit. Ask Rick to continue or raise the reply budget in Settings.", symbol: "scissors", tone: .warning)
            // A stored reply has no limit, so after a relaunch the Continue the chat offers for a spent day is what says it stopped at its budget.
            case .limited where message.reply.limit == .monthlySpend:
                ReplyNote("Budget reached: this month's spending limit in Settings > Usage was reached. Continue lets this chat run one more turn.", symbol: "gauge.with.needle", tone: .warning, action: "Continue", onRetry: onContinue)
            case .limited where message.reply.limit?.isTokens == true || onContinue != nil:
                ReplyNote("Budget reached: this work used its token limit in Settings > Usage. Continue lets it use one more turn of tokens.", symbol: "gauge.with.needle", tone: .warning, action: "Continue", onRetry: onContinue)
            case .limited: ReplyNote("Stopped at its limit before finishing. Say continue to pick up from there.", symbol: "exclamationmark.circle", tone: .warning)
            case .failed(let error), .unavailable(let error): ReplyNote("\(error)", symbol: "exclamationmark.triangle.fill", tone: .error, onRetry: onRetry)
            case .complete, nil: EmptyView()
            }
        }
        if let need = AccessWatch.shared.need(talkKey: false, latest: message.reply.parts) ?? AccessWatch.shared.scripting(in: message.reply.parts) {
            let action = need.action
            ReplyNote("\(need.title)", symbol: "exclamationmark.circle", tone: .warning, action: "\(action.title)") {
                if let bundleID = action.grant { Task { await AccessWatch.shared.grant(bundleID) } } else { _ = NSWorkspace.shared.open(action.url) }
            }
            .help(action.help)
        }
    }

    /// The pointer's action pill or tapback capsule. It is drawn over the gap above the row, not in the row's layout, so replies sit as close as a bubble does.
    @ViewBuilder private var actionLayer: some View {
        if hovering && engages {
            if reacting {
                TapbackCapsule(current: message.reactions[.user], onPick: react).transition(.opacity)
            } else {
                MessageActionPill(rating: message.rating, reacted: message.reactions[.user] != nil, onRate: rate, onReact: { reacting = true }, onReply: { onReply?() }, onCopy: copyText)
                    .transition(.opacity)
            }
        }
    }

    private var turnMenu: some View {
        let live = engages
        let pickReaction: ((String) -> Void)? = live && onReact != nil ? { react($0) } : nil
        let reply: (() -> Void)? = live ? onReply : nil
        let giveRating: ((MessageRating.Value) -> Void)? = live && onRate != nil ? { rate($0) } : nil
        return TurnMenu(message: message, onCopy: copyText, onPaste: onPaste, onRetry: onRetry, onDelete: onDelete, showDetails: $showDetails,
                        onReact: pickReaction, onReply: reply, onRate: giveRating)
    }

    var body: some View {
        switch message.role {
        case .user:
            VStack(alignment: .trailing, spacing: RickSpacing.xxs) {
                if !message.images.isEmpty {
                    HStack(spacing: RickSpacing.xxs) {
                        ForEach(Array(message.images.enumerated()), id: \.offset) { index, image in
                            ImageThumbnail(image: image, cacheKey: "\(message.id)#\(index)", size: 44)
                        }
                    }
                }
                if !message.text.isEmpty {
                    BubbleWidth {
                        VStack(alignment: .leading, spacing: RickSpacing.xs) {
                            if let quote = message.replyTo { ReplyQuoteHeader(quote: quote, onJump: onJump) }
                            userText
                                .font(.rickBody)
                                .foregroundStyle(Color.rickOnSystemAccent)
                                .multilineTextAlignment(.leading)
                                .textSelection(.enabled)
                                .accessibilityLabel(Text("You said: \(message.text)"))
                        }
                        .padding(.horizontal, RickSpacing.md)
                        .padding(.vertical, RickSpacing.sm)
                        .background(bubble.fill(Color.rickAccent).flipsForRightToLeftLayoutDirection(true))
                        .overlay(bubble.fill(Color.rickOnSystemAccent.opacity(flash ? RickOpacity.edge : 0)).flipsForRightToLeftLayoutDirection(true).allowsHitTesting(false))
                        .overlay(alignment: .topLeading) {
                            if let emoji = message.reactions[.rick] {
                                ReactionBadge(emoji: emoji, by: .rick).badgePop(reduceMotion: reduceMotion)
                                    .offset(x: -RickSpacing.xs, y: -RickSpacing.sm)
                            }
                        }
                        .rickAnimation(.success, value: message.reactions[.rick])
                        .rickAnimation(RickMotion.content, value: flash)
                        .contextMenu {
                            Button("Copy", action: copyText)
                            if let onPaste { Button("Paste", action: onPaste) }
                            ShareLink(item: message.text)
                            Button("Look Up") { LookUp.show(message.text) }
                            if onEdit != nil || onReplay != nil || onDelete != nil { Divider() }
                            if let onEdit { Button("Edit", systemImage: "pencil", action: onEdit) }
                            if let onReplay { Button("Try again from here", systemImage: "arrow.clockwise", action: onReplay) }
                            if let onDelete { Button("Delete from here", systemImage: "trash", role: .destructive, action: onDelete) }
                            Divider()
                            Toggle("Show Details", isOn: $showDetails)
                        }
                    }
                }
                if message.via == .phone, endsRun {
                    Text("From iPhone").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                }
            }
            // The room a reaction takes above the bubble's leading corner, so it never lies over the bubble before it or past the transcript's top.
            .padding(.top, message.reactions[.rick] == nil ? 0 : RickSpacing.sm)
            .rickAnimation(RickMotion.content, value: message.reactions[.rick] == nil)
            .padding(.trailing, ChatBubbleShape.reach)
            .frame(maxWidth: .infinity, alignment: .trailing)
        default:
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                if let mine = message.reactions[.user] {
                    ReactionBadge(emoji: mine, by: .user).badgePop(reduceMotion: reduceMotion).frame(maxWidth: .infinity, alignment: .trailing)
                }
                if showDetails, !message.thinking.isEmpty {
                    ThinkingDisclosure(text: message.thinking, duration: thinkingDuration, isStreaming: message.isStreaming && !message.hasText)
                }
                // Parts only ever append, so position is a stable identity: a text
                // segment keeps its Markdown view from the first token to restore.
                ForEach(Array(message.reply.parts.enumerated()), id: \.offset) { index, part in
                    switch part {
                    case .text(let text):
                        FadingMarkdown(text: text, streaming: message.isStreaming && index == message.reply.parts.count - 1, message: message.id, part: index)
                            .textSelection(.enabled)
                            .opacity(message.reply.reverted.isEmpty ? 1 : RickOpacity.dimmed)
                    case .widget(let card):
                        if card.reverted != nil {
                            Label("Undone", systemImage: "arrow.uturn.backward").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                        }
                        WidgetView(card: card, send: onWidgetPress)
                    case .image(let source): ReplyImage(source: source, cacheKey: "\(message.id)#\(index)")
                    case .tool(let step):
                        // A running step is the pill's to show; it joins the list once it has finished.
                        if showDetails, step.status != .running { ToolStepRow(step: step, onWatch: step.name == "browse" ? onWatchBrowser : nil) }
                    }
                }
                if message.isStreaming, !showDetails || message.thinking.isEmpty, shownParts == 0 { StatusSpace() }
                if showDetails, !message.isStreaming, shownParts > 0, let ranOn = message.reply.ranOn {
                    Text(ranOn).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                }
                if showDetails, let memory = message.memory, !message.isStreaming { MemoryUsedNote(use: memory) }
                footer
                if let onQuickReply, !message.quickReplies.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: RickSpacing.xs) {
                            ForEach(message.quickReplies, id: \.self) { reply in
                                Button(reply) { _ = onQuickReply(reply) }.buttonStyle(.rick(.secondary, size: .compact))
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }
                if askingWhy { RatingReasonField(onDone: explain).transition(.opacity) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(flashFill)
            // Flush above the row at its leading edge, clear of the person's bubbles, which sit at the trailing one. It is part of the row's hover region, so the pointer can move up to it.
            .overlay(alignment: .topLeading) { actionLayer.alignmentGuide(.top) { $0[.bottom] } }
            .onHover { inside in
                // Rows move under a still pointer while the panel resizes, which is no hover to fade a pill in or out for.
                var change = Transaction()
                change.disablesAnimations = host?.isTransitioning == true
                withTransaction(change) {
                    hovering = inside
                    if !inside { reacting = false }
                }
            }
            .background(SwipeLeftProbe(active: hovering && engages && onReply != nil) { onReply?() })
            .rickAnimation(.success, value: message.reactions[.user])
            .rickAnimation(RickMotion.content, value: flash)
            .rickAnimation(RickMotion.micro, value: hovering && engages)
            .rickAnimation(RickMotion.micro, value: reacting)
            .contextMenu {
                turnMenu
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Rick said"))
            .accessibilityActions {
                if engages {
                    if onReply != nil { Button("Reply") { onReply?() } }
                    if onRate != nil {
                        Button("Good response") { rate(.up) }
                        Button("Bad response") { rate(.down) }
                    }
                    if onReact != nil { ForEach(Tapback.emoji, id: \.self) { emoji in Button(Tapback.label(emoji)) { react(emoji) } } }
                }
            }
            // Explicit, since the transcript's transaction drops inherited animation. A tool row reveals.
            .rickAnimation(.reveal, value: shownParts)
            .rickAnimation(.reveal, value: showDetails)
            .onAppear {
                if !message.thinking.isEmpty, thinkingStartedAt == nil { thinkingStartedAt = Date() }
            }
            .onChange(of: message.thinking.isEmpty) { _, isEmpty in
                if !isEmpty, thinkingStartedAt == nil { thinkingStartedAt = Date() }
            }
            .onChange(of: message.hasText) { _, hasText in
                if hasText, thinkingDuration == nil, let start = thinkingStartedAt {
                    thinkingDuration = Date.now.timeIntervalSince(start)
                }
            }
        }
    }
}

/// The system dictionary's popover over the pointer, which AppKit offers only from a view.
@MainActor private enum LookUp {
    static func show(_ text: String) {
        guard let window = NSApp.keyWindow, let view = window.contentView else { return }
        view.showDefinition(for: NSAttributedString(string: text), at: view.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }
}

/// The right-click menu of an assistant turn. A view of its own so link and file detection runs when the menu opens, not on every render.
private struct TurnMenu: View {
    let message: DisplayMessage
    let onCopy: () -> Void
    let onPaste: (() -> Void)?
    let onRetry: (() -> Void)?
    let onDelete: (() -> Void)?
    @Binding var showDetails: Bool
    var onReact: ((String) -> Void)?
    var onReply: (() -> Void)?
    var onRate: ((MessageRating.Value) -> Void)?
    @Environment(\.attachmentStore) private var store
    @Environment(\.notchHost) private var host

    private func strings() -> [String] {
        message.reply.parts.flatMap { part -> [String] in
            switch part {
            case .text(let text): [text]
            case .tool(let step): [step.argument, step.result]
            case .widget, .image: []
            }
        }
    }

    var body: some View {
        let pictures = TurnPictures.files(in: message.reply.parts, store: store)
        let targets = TurnTargets.find(in: strings())
        let links = targets.filter { $0.kind == .link }
        let files = targets.filter { $0.kind == .file && !pictures.contains($0.url) }
        if let onReply { Button("Reply", systemImage: "arrowshape.turn.up.left", action: onReply) }
        if let onReact {
            Menu("React", systemImage: "face.smiling") {
                ForEach(Tapback.emoji, id: \.self) { emoji in
                    Button { onReact(emoji) } label: { Text(verbatim: emoji) }.accessibilityLabel(Tapback.label(emoji))
                }
            }
        }
        if onReply != nil || onReact != nil { Divider() }
        Button("Copy", action: onCopy)
        if let onPaste { Button("Paste", action: onPaste) }
        if message.hasText {
            ShareLink(item: message.text)
            Button("Look Up") { LookUp.show(message.text) }
        }
        if !targets.isEmpty || !pictures.isEmpty { Divider() }
        ForEach(Array(pictures.enumerated()), id: \.element) { index, picture in
            let which = pictures.count > 1 ? " \(index + 1)" : ""
            Button("Copy Image\(which)") { TurnPictures.copy(picture) }
            Button("Open Image\(which)") { NSWorkspace.shared.open(picture) }
            Button("Show Image\(which) in Finder") { NSWorkspace.shared.activateFileViewerSelecting([picture]) }
            Button("Save Image\(which) As…") { TurnPictures.save(picture, host: host) }
        }
        ForEach(links, id: \.url) { link in
            Button(links.count > 1 ? LocalizedStringKey("Open \(link.name)") : "Open Link") { NSWorkspace.shared.open(link.url) }
            Button(links.count > 1 ? LocalizedStringKey("Copy Link to \(link.name)") : "Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.url.absoluteString, forType: .string)
            }
        }
        ForEach(targets.filter { $0.kind == .app }, id: \.url) { app in
            Button("Open \(app.name)") { NSWorkspace.shared.open(app.url) }
        }
        ForEach(files, id: \.url) { file in
            Button(files.count > 1 ? LocalizedStringKey("Open \(file.name)") : "Open") { NSWorkspace.shared.open(file.url) }
            Button(files.count > 1 ? LocalizedStringKey("Show \(file.name) in Finder") : "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
        }
        if let onRetry { Button("Try again", systemImage: "arrow.clockwise", action: onRetry) }
        if message.hasText, !message.isNote, !message.isStreaming {
            let reading = MessageReader.shared.isReading(message.id)
            Button(reading ? "Stop reading" : "Read aloud", systemImage: reading ? "speaker.slash" : "speaker.wave.2") { MessageReader.shared.toggle(id: message.id, text: message.text) }
        }
        if onRate != nil || onDelete != nil { Divider() }
        if let onRate {
            Button("Good Response", systemImage: message.rating?.value == .up ? "hand.thumbsup.fill" : "hand.thumbsup") { onRate(.up) }
            Button("Bad Response", systemImage: message.rating?.value == .down ? "hand.thumbsdown.fill" : "hand.thumbsdown") { onRate(.down) }
        }
        if let onDelete { Button("Delete from here", systemImage: "trash", role: .destructive, action: onDelete) }
        Divider()
        Toggle("Show Details", isOn: $showDetails)
    }
}

/// One status line of blank space, so a reply with nothing to show yet still gives the panel a short body instead of none.
private struct StatusSpace: View {
    var body: some View { Text(" ").font(.rickCaption.weight(.medium)).hidden() }
}

/// Decoded thumbnails, so scrolling and streaming never decode an image in `body`.
@MainActor private enum ThumbnailCache {
    static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = Int(min(ProcessInfo.processInfo.physicalMemory / 256, 64 << 20))
        return cache
    }()

    static func cached(_ key: String) -> NSImage? { images.object(forKey: key as NSString) }

    /// Reads and downsamples off the main thread; the result is cached by `key`.
    static func thumbnail(_ source: ImageSource, key: String, pixels: CGFloat, store: AttachmentStore?) async -> NSImage? {
        if let hit = cached(key) { return hit }
        let work = Task.detached(priority: .utility) { Task.isCancelled ? nil : decode(source, pixels: pixels, store: store) }
        guard let decoded = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() }) else { return nil }
        let image = NSImage(cgImage: decoded, size: .zero)
        images.setObject(image, forKey: key as NSString, cost: decoded.bytesPerRow * decoded.height)
        return image
    }

    nonisolated private static func decode(_ source: ImageSource, pixels: CGFloat, store: AttachmentStore?) -> CGImage? {
        let origin: CGImageSource?
        if let url = store?.url(for: source) { origin = CGImageSourceCreateWithURL(url as CFURL, nil) }
        else if source.file == nil, let data = Data(base64Encoded: source.base64Data) { origin = CGImageSourceCreateWithData(data as CFData, nil) }
        else { origin = nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: pixels]
        return origin.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
    }
}

/// Renders an ImageSource, inline or stored, as a small rounded thumbnail.
private struct ImageThumbnail: View {
    let image: ImageSource
    /// Identifies an inline image in the decode cache, e.g. its message id and position. Stored images are keyed by file.
    let cacheKey: String
    var size: CGFloat = 28
    @Environment(\.attachmentStore) private var store
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: NSImage?

    private var key: String { "\(image.file ?? cacheKey)@\(Int(size * displayScale))" }

    var body: some View {
        Group {
            if let thumbnail = loaded ?? ThumbnailCache.cached(key) {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: RickRadius.chip, style: .continuous))
            } else {
                Image(systemName: "photo")
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextTertiary)
                    .frame(width: size, height: size)
                    .background(RoundedRectangle(cornerRadius: RickRadius.chip, style: .continuous).fill(Color.rickSurface))
            }
        }
        .task(id: key) { loaded = await ThumbnailCache.thumbnail(image, key: key, pixels: size * displayScale, store: store) }
        .opensFile(store?.url(for: image))
    }
}

private extension View {
    /// Click or Space opens a stored picture in its default app, and it can be dragged out as the file. An inline picture has no file.
    @ViewBuilder func opensFile(_ url: URL?) -> some View {
        if let url { Button { NSWorkspace.shared.open(url) } label: { self }.buttonStyle(.plain).draggable(url) } else { self }
    }
}

/// A picture the reply made, fitted to the width it is given. Until it decodes, and when its file is gone, its description stands in.
private struct ReplyImage: View {
    let source: ImageSource
    /// Identifies an inline image in the decode cache. Stored images are keyed by file.
    let cacheKey: String
    @Environment(\.attachmentStore) private var store
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loaded: NSImage?
    @State private var missing = false

    private var pixels: CGFloat { NotchMetrics.readingWidth * displayScale }
    private var key: String { "\(source.file ?? cacheKey)@\(Int(pixels))" }

    var body: some View {
        let image = loaded ?? ThumbnailCache.cached(key)
        Group {
            if let image {
                SquareBox {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous))
                }
                .accessibilityLabel(source.name ?? String(localized: "Picture"))
            } else {
                Label(source.name ?? String(localized: "Picture"), systemImage: missing ? "photo.badge.exclamationmark" : "photo")
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextTertiary)
                    .lineLimit(2)
                    .padding(RickSpacing.sm)
                    .background(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous).fill(Color.rickSurface))
            }
        }
        .rickAnimation(.reveal, value: image == nil)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -RickSpacing.xs)))
        .task(id: key) {
            let decoded = await ThumbnailCache.thumbnail(source, key: key, pixels: pixels, store: store)
            guard !Task.isCancelled else { return }
            loaded = decoded
            missing = decoded == nil
        }
        .opensFile(store?.url(for: source))
    }
}

/// Offers its one child a square as wide as the room it has, up to the reading width, so a picture fits the width and never grows taller than it is wide.
/// Tied to width, not to the panel's height, which itself follows the reply and would chase the picture.
private struct SquareBox: Layout {
    private func square(_ proposal: ProposedViewSize) -> ProposedViewSize {
        let side = min(proposal.width ?? .infinity, NotchMetrics.readingWidth)
        return ProposedViewSize(width: side, height: side)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(square(proposal))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: square(proposal))
    }
}

/// One tool or desktop step: a compact row that expands to its full argument and result.
private struct ToolStepRow: View {
    let step: ToolStep
    var onWatch: (() -> Void)?
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.rickContentHidden) private var hidden

    /// A driver tool's argument is already the human line ("Clicking New page in Notion"), so the tool name adds nothing.
    private var isDriverStep: Bool { DriverToolNames.all.contains(step.name) && !step.argument.isEmpty }

    private var symbol: String {
        switch step.status {
        case .running: "progress.indicator"
        case .done: "checkmark.circle"
        case .failed: "xmark.circle"
        case .denied: "hand.raised"
        case .cancelled: "stop.circle"
        }
    }

    private var tint: Color {
        switch step.status {
        case .running: .rickTextSecondary
        case .done: .rickSuccess
        case .failed: .rickError
        case .denied: .rickWarning
        case .cancelled: .rickTextSecondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            HStack(spacing: RickSpacing.sm) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: RickSpacing.xs) {
                        Image(systemName: symbol)
                            .foregroundStyle(tint)
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.variableColor.iterative, isActive: step.status == .running && !reduceMotion && !hidden)
                            .rickAnimation(.snap, value: symbol)
                        if !isDriverStep { Text(step.name).font(.rickCaption.weight(.medium)).lineLimit(1).layoutPriority(1) }
                        Text(step.argument)
                            .foregroundStyle(isDriverStep ? Color.rickTextSecondary : Color.rickTextTertiary)
                            .lineLimit(1).truncationMode(.middle)
                        if step.status == .failed || step.status == .denied, let reason = step.result.split(whereSeparator: \.isNewline).first {
                            Text(reason).foregroundStyle(tint).lineLimit(1).truncationMode(.tail)
                        }
                        Spacer(minLength: 0)
                        if let duration = step.duration {
                            Text(Duration.seconds(duration), format: .units(allowed: [.minutes, .seconds], width: .narrow, fractionalPart: .show(length: 1)))
                                .font(.rickFootnote).monospacedDigit()
                                .foregroundStyle(Color.rickTextTertiary)
                                .layoutPriority(1)
                        }
                        RickChevron(open: expanded)
                    }
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickTextSecondary)
                    .rickHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isDriverStep ? step.argument : "\(step.name) \(step.argument)")
                if let onWatch { Button("Watch", systemImage: "eye", action: onWatch).buttonStyle(.rick(.secondary, size: .compact)) }
            }
            if expanded {
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    if !step.argument.isEmpty { Text(step.argument) }
                    if !step.result.isEmpty { Text(step.result).foregroundStyle(tint == .rickTextSecondary ? Color.rickTextSecondary : tint) }
                }
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .rickAnimation(.morph, value: expanded)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -RickSpacing.xs)))
        .frame(maxWidth: NotchMetrics.readingWidth, alignment: .leading)
    }
}

/// Compact line under a reply that ended early or badly, identical live and restored.
private struct ReplyNote: View {
    let text: LocalizedStringKey
    let symbol: String
    /// A warning or error takes its tone's color; a plain note, such as where Rick stopped, stays tertiary.
    var tone: RickTone?
    var onRetry: (() -> Void)?
    /// What the button says: Retry, or Continue after a token limit.
    var action: LocalizedStringKey = "Retry"

    init(_ text: LocalizedStringKey, symbol: String, tone: RickTone? = nil, action: LocalizedStringKey = "Retry", onRetry: (() -> Void)? = nil) {
        self.text = text; self.symbol = symbol; self.tone = tone; self.action = action; self.onRetry = onRetry
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Label(text, systemImage: symbol)
                .symbolRenderingMode(.hierarchical)
                .font(.rickFootnote)
                .foregroundStyle(tone?.color ?? Color.rickTextTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onRetry {
                Button(action, action: onRetry)
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .font(.rickFootnote.weight(.semibold))
                    .foregroundStyle(Color.rickTextSecondary)
            }
        }
        .padding(.top, RickSpacing.hair)
    }
}

struct AttachmentChip: View {
    let attachment: Attachment
    let onRemove: @MainActor () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var nameWidth = RickSize.chipName

    var body: some View {
        RickChip(remove: Text("Remove \(attachment.filename)"), onRemove: onRemove) {
            if let image = attachment.image {
                ImageThumbnail(image: image, cacheKey: attachment.id, size: 22)
            } else {
                Image(systemName: "doc.text")
                    .font(.rickFootnote)
            }
            Text(attachment.filename)
                .font(.rickCaption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: nameWidth)
        }
        .foregroundStyle(Color.rickTextSecondary)
        .transition(reduceMotion ? .opacity : .asymmetric(
            insertion: .scale(scale: 0.5).combined(with: .offset(y: RickSpacing.sm)).combined(with: .opacity), removal: .opacity))
    }
}

/// Collapsed reasoning shown above an answer. It streams live while open and is saved with the reply.
private struct ThinkingDisclosure: View {
    let text: String
    var duration: TimeInterval?
    var isStreaming = false

    @State private var expanded = false
    @ScaledMetric(relativeTo: .caption) private var maxHeight = RickSize.thinkingMax

    private var title: String {
        if isStreaming { return String(localized: "Thinking…") }
        if let duration, duration >= 0.5 {
            return String(localized: "Thought for \(Int(duration.rounded()))s")
        }
        return String(localized: "Thought process")
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ScrollView {
                Text(text)
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickTextTertiary)
                    .textSelection(.enabled)
                    .frame(maxWidth: NotchMetrics.readingWidth, alignment: .leading)
            }
            .defaultScrollAnchor(isStreaming ? .bottom : .top, for: .sizeChanges)
            .rickScrollEdges()
            .frame(maxHeight: maxHeight)
        } label: {
            HStack(spacing: RickSpacing.xxs) {
                Image(systemName: "brain")
                    .font(.rickFootnote)
                Text(title)
                    .font(.rickCaption.weight(.medium))
            }
            .foregroundStyle(Color.rickTextTertiary)
        }
        .disclosureGroupStyle(RickDisclosureStyle())
    }
}

private let turnsSpace = "turns"

private extension View {
    /// Reports how far this view sits below the top of the transcript content, in 16-point steps. Scrolling does not change it.
    /// Out of sight it reports nothing: a send moves every row into the lazy stack, whose estimates then settle over many passes.
    func measuringAbove(hidden: Bool, steady: SteadyLength, report: @escaping (CGFloat) -> Void) -> some View {
        onGeometryChange(for: CGFloat.self, of: { if hidden { steady.reset() }; return hidden ? 0 : steady(($0.frame(in: .named(turnsSpace)).minY / 16).rounded(.up) * 16) }) { if !hidden { report($0) } }
    }
}

/// Lays its content out at the width offered but reports the content's width when wrapped at the reading width, so the panel can size to the reply
/// without the reply wrapping to a width that is itself being measured. Measuring unwrapped would lay every long line out in full.
private struct NaturalWidth: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let content = subviews[0]
        return CGSize(width: content.sizeThatFits(ProposedViewSize(width: NotchMetrics.readingWidth, height: nil)).width,
                      height: content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: proposal.width, height: nil))
    }
}

/// Hugs its one child, which wraps at 80% of the width offered or the reading width, whichever is less.
private struct BubbleWidth: Layout {
    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min((proposal.width ?? .infinity) * 0.8, NotchMetrics.readingWidth), height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(capped(proposal))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: capped(proposal))
    }
}

/// While a reply runs, a message typed here joins it at the next safe step. Until then it waits as a line the person can take back.
private struct SteerRow: View {
    let chat: ChatStore
    let vm: NotchViewModel
    @State private var draft = ""
    @State private var keyMonitor: Any?
    @FocusState private var focused: Bool
    @ScaledMetric(relativeTo: .footnote) private var markSide = RickSize.rowMark

    var body: some View {
        VStack(spacing: RickSpacing.xs) {
            ForEach(chat.queued) { item in
                HStack(spacing: RickSpacing.xs) {
                    Image(systemName: "clock")
                    Text(item.text).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    RickCloseButton(Text("Take back queued message")) { chat.withdrawQueued(item.id) }
                        .help("Take back queued message")
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Queued, sends after the current step: \(item.text)")
            }
            HStack(spacing: RickSpacing.xs) {
                PillState.resolve(.init(status: chat.foregroundStatus, responding: true)).mark()
                    .frame(width: markSide, height: markSide)
                    .accessibilityHidden(true)
                TextField("Add to this reply", text: $draft, prompt: Text(chat.queued.isEmpty ? "Add to this reply…" : "Queued. Add another…"))
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .accessibilityLabel("Add to this reply")
                    .onSubmit { if chat.queue(draft) { draft = "" } }
                Button { chat.stop() } label: { Image(systemName: "stop.circle.fill") }
                    .buttonStyle(.rick(.ghost, size: .bare)).help("Stop (Esc)").accessibilityLabel("Stop")
            }
        }
        .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
        .onAppear { keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { catchTyping($0) } }
        .onDisappear { keyMonitor.map(NSEvent.removeMonitor); keyMonitor = nil }
    }

    /// While a reply runs the composer is hidden, so typing in the open panel would go nowhere. The first characters land here and the field takes over from there.
    private func catchTyping(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, vm.owns(window), window.isKeyWindow, !(window.firstResponder is NSText),
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              let typed = event.characters, !typed.isEmpty,
              typed.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control && !(0xF700...0xF8FF).contains($0.value) })
        else { return event }
        MainActor.assumeIsolated {
            draft += typed
            focused = true
        }
        return nil
    }
}
