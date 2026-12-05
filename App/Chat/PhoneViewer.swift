import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import RBrowser
import RChat
import RComputer
import RLink
import UniformTypeIdentifiers

/// The iPhone's "View screen": stills, or H.264 video when the phone asks for it, of the Mac sent over the link only while a phone asks, one session per phone and at most `maxViewers` in all.
/// A phone that stops renewing is dropped. Video that cannot run falls back to stills for that session. Rick's own browser is always stills, drawn from its web view.
@MainActor
final class PhoneViewer {
    private final class Session {
        let kind: LinkKind?
        let device: String
        var renewed = ContinuousClock.now
        var task: Task<Void, Never>?
        var live: Live?
        var feedback: VideoFeedback?

        init(kind: LinkKind?, device: String) { (self.kind, self.device) = (kind, device) }
    }

    /// One running video feed: the capture, its encoder, and the task that hands frames to the link. `window` is the task window it follows, nil for a display.
    @MainActor private final class Live {
        let stream: ScreenStream, encoder: VideoEncoder, pump: Task<Void, Never>, window: Int?

        init(stream: ScreenStream, encoder: VideoEncoder, pump: Task<Void, Never>, window: Int?) { (self.stream, self.encoder, self.pump, self.window) = (stream, encoder, pump, window) }

        func stop() async {
            await stream.stop()
            encoder.stop()
            pump.cancel()
        }
    }

    private struct Picture: Sendable { let format: String, data: Data, width: Int, height: Int }

    private static let maxViewers = 2
    private static let maxFPS = 2.0
    private static let maxBrowserFPS = 4.0
    private static let maxEdge = 1600
    private static let lease = Duration.seconds(15)
    /// An unchanged screen is still sent this often, so the phone sees the Mac is live and a change the fingerprint missed does not stay hidden.
    private static let refresh = Duration.seconds(5)
    private nonisolated static let maxBytes = 1 << 20

    private var sessions: [String: Session] = [:]
    /// Where the numbering of each phone's video frames stands, across its sessions, so a stream restarted for the same phone never repeats an epoch or a seq.
    private var positions: [String: (epoch: UInt16, seq: UInt32)] = [:]
    private let send: (LinkControl, String) async throws -> Void
    private let target: () async -> TaskControl.Target?
    private let browser: () -> (any BrowserPreviewing)?
    private let media: ((MediaFrame, String) -> Void)?
    private let drops: ((String) -> Int)?
    /// A phone's viewing ended or was refused, so control it held goes back (`PhoneControl.viewingEnded`).
    var onEnd: ((String) -> Void)?

    /// `media` hands one video frame to the link and `drops` says how many frames the link has dropped for a phone. Without `media`, a phone that asks for video gets stills.
    init(send: @escaping (LinkControl, String) async throws -> Void, target: @escaping () async -> TaskControl.Target?, browser: @escaping () -> (any BrowserPreviewing)?,
         media: ((MediaFrame, String) -> Void)? = nil, drops: ((String) -> Int)? = nil) {
        (self.send, self.target, self.browser, self.media, self.drops) = (send, target, browser, media, drops)
    }

    /// A control message from the phone `device`, which reaches the Mac over `kind`; a kind that is not a view or video one is ignored. Video starts at the high tier on Nearby and medium otherwise.
    func handle(_ control: LinkControl, from device: String, over kind: LinkKind? = nil) {
        switch control.kind {
        case ViewKind.start: if let start = try? control.decode(ViewStart.self) { begin(start, for: device, over: kind) }
        case ViewKind.renew: sessions[device]?.renewed = .now
        case ViewKind.stop: if let session = sessions[device] { Task { await finish(session, device, .stopped) } }
        case StreamKind.keyframe: sessions[device]?.live?.encoder.requestKeyframe()
        case StreamKind.feedback: if let feedback = try? control.decode(VideoFeedback.self) { sessions[device]?.feedback = feedback }
        default: break
        }
    }

    /// The link dropped frames for `device`, so its decoder needs a keyframe to recover (`LinkHost.onMediaDrop`).
    func mediaDropped(for device: String) { sessions[device]?.live?.encoder.requestKeyframe() }

    /// The area the phone's video shows, in Mac global points with a top left origin, and the epoch of the frames now streaming; nil when `device` has no video running.
    func contentRect(for device: String) -> CGRect? { sessions[device]?.live?.stream.contentRect }
    func epoch(for device: String) -> UInt16? { sessions[device]?.live?.encoder.epoch }

    func stopAll() async {
        for (device, session) in sessions { await finish(session, device, .stopped) }
    }

    private func begin(_ start: ViewStart, for device: String, over kind: LinkKind?) {
        guard sessions[device] != nil || sessions.count < Self.maxViewers else {
            onEnd?(device)
            Task { _ = await report(.stopped, String(localized: "Two phones are already viewing this Mac."), to: device) }
            return
        }
        let session = Session(kind: kind, device: device)
        if let old = sessions[device] {
            old.task?.cancel()
            halt(old)
        }
        sessions[device] = session
        if start.target == .display { DisplayWake.shared.keepAwake() }
        session.task = Task {
            guard await report(.streaming, nil, to: device) else { return await finish(session, device, nil) }
            if start.mode == .video, start.target != .browser, !(await video(session, device, start)) { return }
            await run(session, device, start)
        }
    }

    /// Streams video to `device` until the session ends, and returns false. Returns true when video cannot run, after telling the phone, so the stills loop takes over.
    /// Each second it checks the lease and what may be shown; while something is refused the capture is stopped and released, and on resuming it starts again with a keyframe.
    /// A Mac that is locked is not refused: capture is tried and `locked` is reported for as long as the Mac stays locked, with frames still flowing when capture works, so the phone can type the password where it sees the lock screen.
    private func video(_ session: Session, _ device: String, _ start: ViewStart) async -> Bool {
        guard media != nil else { return await unavailable(session, device, String(localized: "This Mac is not set up to stream video.")) }
        let edge = min(max(start.maxDimension, 64), Self.maxEdge)
        var governor = VideoGovernor(tier: session.kind == .nearby ? .high : .medium)
        var status = ViewStatus.streaming
        var seen = (link: drops?(device) ?? 0, encoder: 0)
        var failures = 0, healthy = 0
        defer { halt(session) }
        while !Task.isCancelled {
            if ContinuousClock.now - session.renewed > Self.lease { await finish(session, device, .stopped); return false }
            let task = await target()
            if start.target == .task, task == nil { await finish(session, device, .noTask); return false }
            let next: ViewStatus, refused: Bool
            switch await ScreenView.refusal(window: start.target == .task ? task : nil) {
            case nil: (next, refused) = (ScreenView.isLocked ? .locked : .streaming, false)
            case .noPermission: (next, refused) = (.noPermission, true)
            case .locked: (next, refused) = (.locked, true)
            case .gone: await finish(session, device, .noTask); return false
            }
            if next != status {
                status = next
                guard await report(status, nil, to: device) else { await finish(session, device, nil); return false }
            }
            guard !refused else { halt(session); try? await Task.sleep(for: .seconds(1)); continue }
            if let live = session.live {
                if live.encoder.failed { return await unavailable(session, device, String(localized: "The video encoder could not start.")) }
                if !live.stream.isLive {
                    halt(session)
                    if !ScreenView.isLocked { failures += 1; healthy = 0 }
                } else if start.target == .task, live.window != task?.windowID { halt(session) }
            }
            if failures >= 3 { return await unavailable(session, device, String(localized: "Screen capture keeps stopping.")) }
            if session.live == nil {
                do {
                    session.live = try await open(session, device, start, task: task, tier: governor.tier, edge: edge)
                    seen.encoder = 0
                } catch is ScreenView.Refusal {
                } catch where ScreenView.isLocked {
                } catch {
                    return await unavailable(session, device, error.localizedDescription)
                }
            }
            if let live = session.live {
                healthy += 1
                if healthy == 30 { failures = 0 }
                let linkDrops = drops?(device) ?? 0, encoderDrops = live.encoder.drops
                let sendDrops = max(0, linkDrops - seen.link) + max(0, encoderDrops - seen.encoder)
                seen = (linkDrops, encoderDrops)
                let feedback = session.feedback
                session.feedback = nil
                if let tier = governor.decide(sendDrops: sendDrops, feedback: feedback) { await retier(live, to: tier, edge: edge, device: device) }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    private func open(_ session: Session, _ device: String, _ start: ViewStart, task: TaskControl.Target?, tier: VideoTier, edge: Int) async throws -> Live {
        let profile = tier.profile
        let encoder = VideoEncoder(bitrate: profile.bitrate, fps: profile.fps, after: positions[device] ?? (0, 0))
        let source: ScreenStream.Source
        switch (start.target, task) {
        case (.task, let task?): source = .window(task)
        default: source = .display(near: task)
        }
        let stream: ScreenStream
        do { stream = try await ScreenStream.start(source, longestSide: min(profile.longestSide, edge), fps: profile.fps) { encoder.submit($0) } } catch {
            encoder.stop()
            throw error
        }
        let pump = Task { [weak self] in for await frame in encoder.frames { self?.media?(frame, device) } }
        return Live(stream: stream, encoder: encoder, pump: pump, window: start.target == .task ? task?.windowID : nil)
    }

    /// Moves the feed to `tier`, forces a keyframe and tells the phone the size it now gets.
    private func retier(_ live: Live, to tier: VideoTier, edge: Int, device: String) async {
        let profile = tier.profile
        live.encoder.retune(bitrate: profile.bitrate, fps: profile.fps)
        guard let size = try? await live.stream.reconfigure(longestSide: min(profile.longestSide, edge), fps: profile.fps),
              let control = try? LinkControl(kind: StreamKind.tier, VideoTierChanged(tier: tier, width: size.width, height: size.height, fps: Int(profile.fps))) else { return }
        try? await send(control, device)
    }

    /// Ends the session's video feed, if any, and releases its capture and encoder.
    private func halt(_ session: Session) {
        guard let live = session.live else { return }
        session.live = nil
        positions[session.device] = live.encoder.position
        Task { await live.stop() }
    }

    /// Tells the phone video cannot run and returns true so the stills loop starts; false when the phone is gone.
    private func unavailable(_ session: Session, _ device: String, _ reason: String) async -> Bool {
        guard await report(.videoUnavailable, reason, to: device) else { await finish(session, device, nil); return false }
        return true
    }

    private func run(_ session: Session, _ device: String, _ start: ViewStart) async {
        let interval = Duration.seconds(1 / min(max(start.fps, 0.2), start.target == .browser ? Self.maxBrowserFPS : Self.maxFPS))
        let edge = min(max(start.maxDimension, 64), Self.maxEdge)
        var status = ViewStatus.streaming, seq = 0
        var sent: (fingerprint: UInt64, at: ContinuousClock.Instant)?
        while !Task.isCancelled {
            if ContinuousClock.now - session.renewed > Self.lease { return await finish(session, device, .stopped) }
            var next = status
            do {
                let task = await target()
                let still: (image: CGImage, app: String?, title: String?)?
                switch start.target {
                case .display: still = try await ScreenView.display(near: task, maxEdge: edge).map { ($0.image, $0.app, $0.title) }
                case .task:
                    guard let task else { return await finish(session, device, .noTask) }
                    still = try await ScreenView.window(task, maxEdge: edge).map { ($0.image, $0.app, $0.title) }
                case .browser:
                    guard let browser = browser(), let activity = browser.activity else { return await finish(session, device, .noTask) }
                    still = await browser.preview(maxDimension: edge).map { ($0, String(localized: "Mac browser"), activity.title) }
                }
                if let still {
                    next = .streaming
                    if status != .streaming {
                        status = .streaming
                        sent = nil
                        guard await report(.streaming, nil, to: device) else { return await finish(session, device, nil) }
                    }
                    let due = sent.map { ContinuousClock.now - $0.at > Self.refresh } ?? true
                    let (fingerprint, picture) = await Self.encode(still.image, unlessLike: due ? nil : sent?.fingerprint)
                    if let picture {
                        seq += 1
                        sent = (fingerprint, ContinuousClock.now)
                        let frame = ViewFrame(seq: seq, width: picture.width, height: picture.height, format: picture.format, data: picture.data, app: still.app, title: still.title)
                        guard await deliver(frame, to: device) else { return await finish(session, device, nil) }
                    }
                }
            } catch let refusal as ScreenView.Refusal {
                switch refusal {
                case .noPermission: next = .noPermission
                case .locked: next = .locked
                case .gone: return await finish(session, device, .noTask)
                }
            } catch {}
            if next != status {
                status = next
                guard await report(status, nil, to: device) else { return await finish(session, device, nil) }
            }
            try? await Task.sleep(for: interval)
        }
    }

    /// Removes the session and tells the phone why, unless `final` is nil because the link is gone. A session already replaced or ended does nothing.
    private func finish(_ session: Session, _ device: String, _ final: ViewStatus?) async {
        guard sessions[device] === session else { return }
        sessions[device] = nil
        if sessions.isEmpty { DisplayWake.shared.release() }
        session.task?.cancel()
        halt(session)
        onEnd?(device)
        if let final { _ = await report(final, nil, to: device) }
    }

    private func report(_ status: ViewStatus, _ reason: String?, to device: String) async -> Bool {
        guard let control = try? LinkControl(kind: ViewKind.state, ViewState(status: status, reason: reason)) else { return false }
        return (try? await send(control, device)) != nil
    }

    private func deliver(_ frame: ViewFrame, to device: String) async -> Bool {
        guard let control = try? LinkControl(kind: ViewKind.frame, frame) else { return false }
        return (try? await send(control, device)) != nil
    }

    /// The fingerprint of `image`, and its picture unless the fingerprint equals `previous`. Fingerprint: the image drawn once into a 64 x 64 gray grid, O(pixels), then FNV-1a over its 4096 bytes.
    /// Picture: HEIC at quality 0.6, then 0.4 and 0.25 while it is over `maxBytes`; JPEG the same way when HEIC cannot be made. At most six encodes of one image.
    @concurrent private static func encode(_ image: CGImage, unlessLike previous: UInt64?) async -> (UInt64, Picture?) {
        var grid = [UInt8](repeating: 0, count: 64 * 64)
        grid.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let fingerprint = grid.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        guard fingerprint != previous else { return (fingerprint, nil) }
        for (type, format) in [(UTType.heic, "heic"), (.jpeg, "jpeg")] {
            var best: Data?
            for quality in [0.6, 0.4, 0.25] {
                let data = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { break }
                CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                guard CGImageDestinationFinalize(destination) else { break }
                best = data as Data
                if data.length <= maxBytes { break }
            }
            if let best { return (fingerprint, Picture(format: format, data: best, width: image.width, height: image.height)) }
        }
        return (fingerprint, nil)
    }
}
