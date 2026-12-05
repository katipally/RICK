import Foundation
import Testing
@testable import RLink

struct LinkViewTests {
    private func roundTrip<T: Codable & Equatable>(_ kind: String, _ value: T) throws {
        let control = try LinkControl(kind: kind, value)
        let received = try Wire.decode(LinkControl.self, from: try Wire.encode(control))
        #expect(received.kind == kind)
        #expect(try received.decode(T.self) == value)
    }

    @Test func everyViewBodySurvivesTheWire() throws {
        try roundTrip(ViewKind.start, ViewStart(target: .task, maxDimension: 1280, fps: 1.5))
        try roundTrip(ViewKind.start, ViewStart(target: .display, maxDimension: 1920, fps: 30, mode: .video))
        try roundTrip(ViewKind.start, ViewStart(target: .browser, maxDimension: 1280, fps: 4))
        try roundTrip(ViewKind.renew, ViewRenew())
        try roundTrip(ViewKind.stop, ViewStop())
        try roundTrip(ViewKind.frame, ViewFrame(seq: 3, width: 1600, height: 900, format: "heic", data: Data(repeating: 9, count: 5000), app: "Safari", title: nil))
        for status in [ViewStatus.streaming, .noPermission, .locked, .noTask, .stopped, .videoUnavailable] {
            try roundTrip(ViewKind.state, ViewState(status: status, reason: status == .stopped ? "done" : nil))
        }
    }

    @Test func aFrameStaysUnderTheLinkLimitAtItsLargestSize() throws {
        let frame = ViewFrame(seq: 1, width: 1600, height: 1600, format: "jpeg", data: Data(repeating: 1, count: 1 << 20))
        let wire = try LinkMessage.control(LinkControl(kind: ViewKind.frame, frame)).wire()
        #expect(wire.count < Frame.limit)
    }

    @Test func aStatusFromAnOlderMacThatThisBuildDoesNotKnowReadsAsLocked() throws {
        let old = Data(#"{"status":"sensitive"}"#.utf8)
        #expect(try Wire.decode(ViewState.self, from: old).status == .locked)
    }

    @Test func aBrowserStartKeepsItsWireName() throws {
        let start = Data(#"{"target":"browser","maxDimension":1280,"fps":4}"#.utf8)
        #expect(try Wire.decode(ViewStart.self, from: start).target == .browser)
    }

    @Test func aStartWithoutAModeIsASnapshotStart() throws {
        let old = Data(#"{"target":"display","maxDimension":1280,"fps":1}"#.utf8)
        #expect(try Wire.decode(ViewStart.self, from: old).mode == .snapshot)
    }
}
