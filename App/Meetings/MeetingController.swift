@preconcurrency import AVFoundation
import Observation
import RHome
import RMeetings

/// The app's side of Meetings: the offer and the recording state that the pill and the Meetings tab show, and the microphone a recording needs.
/// While a meeting records it holds one lease on the shared audio engine and feeds the service's `micSink`; the engine rebuilds itself when the input device changes and the lease stays.
@MainActor @Observable
final class MeetingController {
    let service: MeetingService
    private(set) var prompt: MeetingPrompt?
    private(set) var state = MeetingRecordingState.idle
    /// Set when the microphone did not open for the recording in progress; the other side of the call still records.
    private(set) var micProblem: String?
    /// Told of each offer and of each one taken down, by the service or by an answer, so a notification can follow the pill.
    @ObservationIgnored var onOffer: ((MeetingPrompt) -> Void)?
    @ObservationIgnored var onWithdrawn: ((UUID) -> Void)?
    /// Told when the write-up of a meeting ended, finished or failed, with the meeting's id.
    @ObservationIgnored var onFinished: ((String) -> Void)?
    @ObservationIgnored private let audio: VoiceAudioEngine
    @ObservationIgnored private var lease: AudioLease?
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []

    var store: MeetingStore { service.store }

    init(service: MeetingService, audio: VoiceAudioEngine) {
        self.service = service
        self.audio = audio
    }

    /// Follows the service's three streams until it shuts down.
    func start() {
        guard watchers.isEmpty else { return }
        watchers = [
            Task { for await offer in service.signals { prompt = offer; onOffer?(offer) } },
            Task { for await id in service.withdrawn { if prompt?.id == id { prompt = nil }; onWithdrawn?(id) } },
            Task { for await next in service.recordingState { follow(next) } }
        ]
    }

    /// Ends the recording, stops the service for good and lets the microphone go. Awaited before the data folder is erased.
    func shutdown() async {
        await service.shutdown()
        watchers.forEach { $0.cancel() }
        watchers = []
        prompt = nil
        closeMic()
    }

    /// What the pill shows for Meetings: the offer wherever it is, and the recording or the write-up only under a closed notch, since an open one has the tab.
    func pill(closed: Bool) -> PillState.Meeting? {
        if prompt != nil { return .prompt }
        guard closed else { return nil }
        switch state {
        case .idle: return nil
        case .recording: return .recording
        case .processing: return .processing
        }
    }

    func accept(_ id: UUID? = nil) {
        guard let offer = prompt, id == nil || id == offer.id else { return }
        prompt = nil
        onWithdrawn?(offer.id)
        Task { await service.accept(offer) }
    }

    func decline(_ id: UUID? = nil) {
        guard let offer = prompt, id == nil || id == offer.id else { return }
        prompt = nil
        onWithdrawn?(offer.id)
        service.decline(offer)
    }

    func stop() { Task { await service.stopRecording() } }

    private static let rangePage = 100
    private static let rangePages = 5
    private static let longestMeeting: TimeInterval = 12 * 3_600

    /// Where recorded meetings overlap `interval`, for the scrubber's meeting strip; one still recording ends now. Reads newest-first pages until one starts before any meeting
    /// that began earlier could still reach `interval`, at most `rangePages` of them, so a wide interval costs a bounded number of queries.
    func ranges(in interval: DateInterval) async -> [DateInterval] {
        var found: [DateInterval] = [], cursor = interval.end
        for _ in 0..<Self.rangePages {
            guard let page = try? await store.meetings(limit: Self.rangePage, before: cursor), let oldest = page.last else { break }
            found += page.compactMap { record in
                let end = max(record.ended ?? Date.now, record.started)
                return end > interval.start ? DateInterval(start: record.started, end: end) : nil
            }
            cursor = oldest.started
            if page.count < Self.rangePage || cursor < interval.start.addingTimeInterval(-Self.longestMeeting) { break }
        }
        return found
    }

    private func follow(_ next: MeetingRecordingState) {
        if case .processing(let id, _) = state, next != state { onFinished?(id) }
        state = next
        guard case .recording = next else { closeMic(); return }
        guard lease == nil, opening == nil else { return }
        micProblem = nil
        let sink = service.micSink
        opening = Task {
            do {
                let taken = try await audio.listen { _ in sink }
                if case .recording = state { lease = taken } else { taken.release() }
            } catch {
                RickLog.error("Meeting microphone did not open: \(error.localizedDescription)")
                micProblem = String(localized: "Rick couldn’t open the microphone, so your side of the call isn’t recorded. Check Microphone access in System Settings.")
            }
            if !Task.isCancelled { opening = nil }
        }
    }

    private func closeMic() {
        opening?.cancel()
        opening = nil
        lease?.release()
        lease = nil
        micProblem = nil
    }
}
