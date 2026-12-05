import CoreGraphics
import Foundation
import ImageIO
import Observation
import RCore
import RLink
import SwiftUI

/// What the phone sees of the Mac's screen. Nothing streams until `open` and the viewer has a size, and everything stops on `close`, in the background or when the link goes.
/// A still for a task card or the browser card is one frame of the same stream: asked for, kept, and stopped.
@MainActor @Observable
final class ViewerModel {
    enum Condition {
        case connecting, reconnecting, live, lowQuality, paused, locked, noPermission, noTask, unreachable

        /// The phone may take the Mac over. A locked Mac is the one it is taken over for, to type the password.
        var allowsControl: Bool { self == .live || self == .lowQuality || self == .locked }
    }

    /// Sent one at a time, in the order made. Typed text stays a `KeyInput` until it leaves, so neighbors can still merge.
    private enum Outgoing {
        case control(LinkControl)
        case key(KeyInput)
    }

    struct Still {
        let task: TaskID
        let image: CGImage
    }

    private static let fps = 2.0
    /// The Mac sends its browser as stills drawn from the page, which it can do faster than screen stills.
    private static let browserFPS = 4.0
    private static let pixelCap = 1600.0
    private static let beat = Duration.seconds(1)
    private static let renewBeats = 5
    /// A stream that needs a keyframe asks again after this if none came.
    private static let keyframeCooldown = Duration.seconds(1)
    /// A still the Mac never answers frees the stream after this, so the next card can ask.
    private static let stillTimeout = Duration.seconds(10)
    /// The Mac repeats its last frame every 5 s, so this long without a frame or a state means the stream is gone.
    private static let silence = Duration.seconds(12)
    /// Text waits this long at the head of the outbox so keystrokes made in a burst leave as one request.
    private static let typingBurst = Duration.milliseconds(30)
    /// A held key's repeats are dropped while this many sends or more are still waiting, so a slow link never queues seconds of them.
    private static let repeatBacklog = 2
    /// A stream the Mac ends with no reason, such as an expired lease, is asked for once more after this.
    private static let restartAfter = Duration.seconds(2)

    /// What the open viewer watches; nil while it is closed.
    private(set) var target: ViewTarget?
    /// The task whose window the viewer follows, for the Stop task button.
    private(set) var task: TaskID?
    private(set) var image: CGImage?
    /// The pixel size of the video being drawn; nil while the picture, if any, is a still.
    private(set) var videoSize: CGSize?
    /// The Mac dropped to its lowest video tier.
    private(set) var lowQuality = false
    private(set) var appName: String?
    private(set) var windowTitle: String?
    private(set) var state: ViewState?
    /// The stream went quiet and was asked for again.
    private(set) var stale = false
    /// The latest still of a running task, for its card.
    private(set) var still: Still?
    /// The latest still of Rick's browser on the Mac and its page title, for the browser card. Nil once the Mac says nothing is open there; kept while the Mac is out of reach.
    private(set) var browserStill: (image: CGImage, title: String?)?
    /// Counts returns to the foreground, so a card knows to ask for a fresh still.
    private(set) var wakes = 0
    /// Who drives the Mac, from its last `control.state`. Idle whenever nothing streams.
    private(set) var control = ControlDriver.idle
    private(set) var controlReason: String?

    @ObservationIgnored let renderer = VideoRenderer()
    @ObservationIgnored private var link: LinkClient?
    @ObservationIgnored private var outbox: [Outgoing] = []
    @ObservationIgnored private var sender: Task<Void, Never>?
    @ObservationIgnored private var renew: Task<Void, Never>?
    @ObservationIgnored private var decoding: Task<Void, Never>?
    @ObservationIgnored private var stillTimer: Task<Void, Never>?
    @ObservationIgnored private var restart: Task<Void, Never>?
    @ObservationIgnored private var restarted = false
    @ObservationIgnored private var videoAvailable = true
    @ObservationIgnored private var keyframeAsked: ContinuousClock.Instant?
    @ObservationIgnored private var incoming: LinkControl?
    @ObservationIgnored private var stillOf: (target: ViewTarget, task: TaskID?)?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var pixels = 0.0
    @ObservationIgnored private var lastSeq = -1
    @ObservationIgnored private var heard = ContinuousClock.now

    var isOpen: Bool { target != nil }

    /// The size of whatever is on screen, in pixels.
    var pixelSize: CGSize? { videoSize ?? image.map { CGSize(width: $0.width, height: $0.height) } }

    var linkUp: Bool { link.map { $0.state != .offline } ?? false }

    /// Why the Mac cannot be viewed right now, or nil when it can.
    var unreachable: LocalizedStringKey? {
        guard !linkUp else { return nil }
        return link?.localNetworkDenied == true
            ? "Allow Local Network for Rick in Settings to reach your Mac directly on this network."
            : "Your Mac isn't reachable directly right now. It needs to be awake with Rick running."
    }

    var condition: Condition {
        guard linkUp else { return .unreachable }
        switch state?.status {
        case .locked: return .locked
        case .noPermission: return .noPermission
        case .noTask: return .noTask
        case .stopped: return .paused
        // A status this build does not know is a stream too, so a Mac that is newer than the phone never blanks it.
        default: return stale ? .reconnecting : pixelSize == nil ? .connecting : lowQuality ? .lowQuality : .live
        }
    }

    func attach(link: LinkClient?) {
        self.link = link
        sender?.cancel()
        (outbox, sender) = ([], nil)
        guard let link else { return }
        link.onControl = { [weak self] in self?.receive($0) }
        link.onMedia = { [weak self] in self?.play($0) }
    }

    // MARK: viewer

    func open(_ target: ViewTarget, task: TaskID? = nil) {
        finishStill()
        end()
        clearPicture()
        (appName, windowTitle, state, restarted, videoAvailable) = (nil, nil, nil, false, true)
        (self.target, self.task) = (target, task)
    }

    func close() {
        end()
        clearPicture()
        (target, task, appName, windowTitle, state) = (nil, nil, nil, nil, nil)
    }

    /// The viewer knows its size, which sets the frame size asked for. A small change in size keeps the stream as it is.
    func resize(longSide: CGFloat, scale: CGFloat) {
        guard let target, longSide > 0 else { return }
        let wanted = min(longSide * scale, Self.pixelCap).rounded()
        guard !started || abs(wanted - pixels) > pixels / 4 else { return }
        pixels = wanted
        begin(target)
    }

    func suspend() {
        suspended = true
        finishStill()
        still = nil
        browserStill = nil
        guard target != nil else { return }
        end()
        clearPicture()
        state = ViewState(status: .stopped)
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        wakes += 1
        guard let target else { return }
        state = nil
        begin(target)
    }

    /// The Mac keeps no stream across a link, so a link that comes back asks again.
    func linkChanged() {
        started = false
        renew?.cancel()
        clearPicture()
        finishStill()
        (control, controlReason) = (.idle, nil)
        guard linkUp, let target else { return }
        state = nil
        begin(target)
    }

    // MARK: still

    /// One frame of `target`: the window of `task`, or with `.browser` and no task, Rick's browser.
    func requestStill(of task: TaskID?, target: ViewTarget = .task, longSide: CGFloat, scale: CGFloat) {
        guard self.target == nil, stillOf == nil, linkUp, !suspended, longSide > 0 else { return }
        stillOf = (target, task)
        pixels = min(longSide * scale, Self.pixelCap).rounded()
        begin(target)
        stillTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.stillTimeout)
            if !Task.isCancelled { self?.finishStill() }
        }
    }

    private func finishStill() {
        stillTimer?.cancel()
        guard stillOf != nil else { return }
        stillOf = nil
        end()
    }

    // MARK: stream

    private func begin(_ target: ViewTarget) {
        guard linkUp, !suspended, pixels > 0 else { return }
        lastSeq = -1
        heard = .now
        stale = false
        started = true
        renderer.reset()
        keyframeAsked = nil
        send(ViewKind.start, ViewStart(target: target, maxDimension: Int(pixels), fps: target == .browser ? Self.browserFPS : Self.fps, mode: stillOf == nil && videoAvailable ? .video : .snapshot))
        renew?.cancel()
        renew = Task { [weak self] in
            var beats = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.beat)
                beats += 1
                if !Task.isCancelled { self?.tick(beats) }
            }
        }
    }

    private func tick(_ beats: Int) {
        if videoSize != nil {
            let report = renderer.report()
            send(StreamKind.feedback, VideoFeedback(decodedFps: report.fps, dropped: report.dropped, lateMs: report.lateMs, lastSeq: report.lastSeq))
        }
        guard beats.isMultiple(of: Self.renewBeats) else { return }
        send(ViewKind.renew, ViewRenew())
        guard let target, state?.status ?? .streaming == .streaming, ContinuousClock.now - heard > Self.silence else { return }
        clearPicture()
        begin(target)
        stale = true
    }

    /// No picture, so no pixels of the Mac stay in the layer or in memory.
    private func clearPicture() {
        image = nil
        videoSize = nil
        lowQuality = false
        renderer.clear()
    }

    private func end() {
        renew?.cancel()
        restart?.cancel()
        (control, controlReason) = (.idle, nil)
        guard started else { return }
        started = false
        send(ViewKind.stop, ViewStop())
    }

    // MARK: control

    func requestControl(take: Bool) { send(InputKind.controlRequest, ControlRequest(take: take)) }

    /// A repeat of a held key is dropped while earlier sends are still waiting. Plain text joins the text before it. O(1).
    func sendKey(_ input: KeyInput, repeating: Bool = false) {
        guard !repeating || outbox.count <= Self.repeatBacklog else { return }
        queue(.key(input))
    }

    /// Only a move is newest-wins. Every other action keeps its order, and carries the position the Mac acts on.
    func sendPointer(_ input: PointerInput) {
        guard input.action == .move else { return send(InputKind.pointer, input) }
        if let move = try? LinkControl(kind: InputKind.pointer, input) { link?.sendCoalesced(move, key: InputKind.pointer) }
    }

    private func send(_ kind: String, _ body: some Encodable) {
        if let control = try? LinkControl(kind: kind, body) { queue(.control(control)) }
    }

    private func queue(_ item: Outgoing) {
        guard link != nil else { return }
        if case .key(let more) = item, case .key(let last)? = outbox.last, let text = last.text, let extra = more.text, last.modifiers.isEmpty, more.modifiers.isEmpty {
            outbox[outbox.count - 1] = .key(KeyInput(text: text + extra))
        } else {
            outbox.append(item)
        }
        guard sender == nil else { return }
        sender = Task { await drain() }
    }

    private func drain() async {
        while !Task.isCancelled, !outbox.isEmpty {
            if case .key(let head) = outbox[0], head.text != nil {
                try? await Task.sleep(for: Self.typingBurst)
                guard !Task.isCancelled, !outbox.isEmpty else { break }
            }
            let item = outbox.removeFirst()
            guard let link else { break }
            switch item {
            case .control(let control): try? await link.send(control)
            case .key(let input): if let control = try? LinkControl(kind: InputKind.key, input) { try? await link.send(control) }
            }
        }
        if !Task.isCancelled { sender = nil }
    }

    // MARK: receive

    private func receive(_ control: LinkControl) {
        heard = .now
        if stale { stale = false }
        switch control.kind {
        case ViewKind.frame:
            incoming = control
            if decoding == nil { decoding = Task { await decodeFrames() } }
        case ViewKind.state:
            if let next = try? control.decode(ViewState.self) { apply(next) }
        case InputKind.controlState:
            if let next = try? control.decode(ControlState.self) { (self.control, controlReason) = (next.driver, next.reason) }
        case StreamKind.tier:
            if let tier = try? control.decode(VideoTierChanged.self) { lowQuality = tier.tier == .low }
        default: break
        }
    }

    private func apply(_ next: ViewState) {
        state = next
        if next.status == .videoUnavailable {
            videoAvailable = false
            state = nil
            return clearPicture()
        }
        guard next.status != .streaming else { return }
        clearPicture()
        if next.status == .noTask, stillOf?.target == .browser { browserStill = nil }
        finishStill()
        if [.locked, .noPermission].contains(next.status) { still = nil }
        if next.status == .noTask {
            renew?.cancel()
            started = false
            (control, controlReason) = (.idle, nil)
        }
        if next.status == .stopped, (next.reason ?? "").isEmpty, let target, !suspended, !restarted {
            restart = Task { [weak self] in
                try? await Task.sleep(for: Self.restartAfter)
                guard !Task.isCancelled, let self, self.state?.status == .stopped, self.target == target, !self.suspended else { return }
                restarted = true
                state = nil
                begin(target)
            }
        }
    }

    /// Decodes only the newest waiting frame, so a slow phone skips frames instead of falling behind. O(frames received).
    private func decodeFrames() async {
        while let control = incoming {
            incoming = nil
            if let frame = await Task.detached(priority: .userInitiated, operation: { Decoded(control) }).value { show(frame) }
        }
        decoding = nil
    }

    private func play(_ frame: MediaFrame) {
        heard = .now
        if stale { stale = false }
        guard stillOf == nil, target != nil, videoAvailable, showsFrames else { return }
        if renderer.show(frame) {
            restarted = false
            clearState()
            image = nil
            if videoSize != renderer.size { videoSize = renderer.size }
            if frame.keyframe { keyframeAsked = nil }
        } else if keyframeAsked.map({ ContinuousClock.now - $0 >= Self.keyframeCooldown }) ?? true {
            keyframeAsked = .now
            send(StreamKind.keyframe, KeyframeRequest())
        }
    }

    private func show(_ frame: Decoded) {
        guard frame.seq > lastSeq, showsFrames else { return }
        lastSeq = frame.seq
        if let wanted = stillOf {
            if wanted.target == .browser { browserStill = (frame.image, frame.title) } else if let task = wanted.task { still = Still(task: task, image: frame.image) }
            return finishStill()
        }
        guard target != nil else { return }
        restarted = false
        (image, appName, windowTitle) = (frame.image, frame.app, frame.title)
        clearState()
    }

    /// A locked Mac may keep streaming its lock screen, so a password can be typed where it is seen.
    private var showsFrames: Bool { state.map { $0.status == .streaming || $0.status == .locked } ?? true }

    /// A frame ends whatever the last state said, except that the Mac is locked: only the Mac's next state ends that.
    private func clearState() {
        if state?.status != .locked { state = nil }
    }

    private struct Decoded: @unchecked Sendable {
        let seq: Int
        let image: CGImage
        let app: String?
        let title: String?

        /// The bytes are HEIC or JPEG; ImageIO tells which, and decodes now so the main actor only draws.
        init?(_ control: LinkControl) {
            guard let frame = try? control.decode(ViewFrame.self),
                  let source = CGImageSourceCreateWithData(frame.data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
            (seq, self.image, app, title) = (frame.seq, image, frame.app, frame.title)
        }
    }
}
