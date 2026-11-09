import Foundation
import Synchronization
import Testing
import RHome
@testable import RMeetings

private final class Clock: Sendable {
    private let value = Mutex(Date())
    func now() -> Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 += seconds } }
}

@Test func aCallThatJoinsWhileTheCalendarOffersReplacesThatOfferWithTheCallItself() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("service-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = MeetingStore(database: try await MeetingDatabase.open(directory: directory), directory: directory)
    let clock = Clock(), held = Mutex<[AudioProcess]>([])
    let event = UpcomingEvent(id: "e", title: "Sync", start: clock.now() - 30, end: clock.now() + 1800, location: "https://zoom.us/j/9")
    let settings = { var on = RickSettings(); on.meetingsEnabled = true; return on }()
    let detector = MeetingDetector(calendar: { [event] }, focusedURL: { nil }, processes: { held.withLock { $0 } }, now: { clock.now() })
    let service = MeetingService(store: store, settings: { settings }, detector: detector, summarize: { _ in MeetingSummary(summary: "") })
    service.start()

    var offers = service.signals.makeAsyncIterator(), retractions = service.withdrawn.makeAsyncIterator()
    let early = try #require(await offers.next())
    #expect(early.candidate.source == .calendar)

    held.withLock { $0 = [AudioProcess(objectID: 2, pid: 11, bundleID: "us.zoom.xos.helper", isRunningInput: true, isRunningOutput: true)] }
    let ticker = Task { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)); clock.advance(3) } }
    let call = try #require(await offers.next())
    #expect(call.candidate.source == .callApp && call.candidate.bundleID == "us.zoom.xos" && call.candidate.eventID == "e")
    #expect(await retractions.next() == early.id)
    ticker.cancel()
    await service.shutdown()
}
