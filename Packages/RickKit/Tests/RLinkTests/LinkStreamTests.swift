import Foundation
import Testing
@testable import RLink

struct MediaFrameTests {
    /// Two NAL units, `a` and `b` bytes long.
    private func avcc(_ a: Int, _ b: Int) -> Data {
        func nal(_ count: Int) -> Data { Data([0, 0, UInt8(count >> 8), UInt8(count & 0xFF)]) + Data(repeating: 0x65, count: count) }
        return nal(a) + nal(b)
    }

    private func frame(keyframe: Bool, seq: UInt32 = 7, payload: Data? = nil) -> MediaFrame {
        MediaFrame(epoch: 3, seq: seq, keyframe: keyframe, pts: 1_234_567_890_123, width: 1920, height: 1080,
                   parameterSets: keyframe ? [Data([0x67, 1, 2]), Data([0x68, 3])] : [], payload: payload ?? avcc(10, 300))
    }

    @Test func aKeyframeAndADeltaFrameRoundTripInBinary() throws {
        for original in [frame(keyframe: true), frame(keyframe: false)] {
            let wire = try LinkMessage.media(original).wire()
            #expect(wire.first == MediaFrame.tag)
            #expect(try LinkMessage(wire: wire) == .media(original))
        }
    }

    @Test func theHeaderIsCompact() throws {
        let delta = frame(keyframe: false, payload: avcc(1, 1))
        #expect(try delta.wire().count == MediaFrame.headerSize + delta.payload.count)
    }

    @Test func aSliceWithAnOffsetStartDecodes() throws {
        let original = frame(keyframe: true)
        let padded = Data([9, 9]) + (try original.wire())
        #expect(try MediaFrame(wire: padded.dropFirst(2)) == original)
    }

    @Test func malformedAndTruncatedInputThrows() throws {
        let good = try frame(keyframe: true).wire()
        for cut in [0, 1, 5, MediaFrame.headerSize - 1, MediaFrame.headerSize + 1, good.count - 1] {
            #expect(throws: LinkError.malformed) { try MediaFrame(wire: good.prefix(cut)) }
        }
        var wrongTag = good
        wrongTag[0] = 0x7B
        #expect(throws: LinkError.malformed) { try MediaFrame(wire: wrongTag) }
        var reservedFlag = good
        reservedFlag[1] = 0b11
        #expect(throws: LinkError.malformed) { try MediaFrame(wire: reservedFlag) }
        var hugeSet = good
        hugeSet[MediaFrame.headerSize] = 0xFF
        #expect(throws: LinkError.malformed) { try MediaFrame(wire: hugeSet) }
        #expect(throws: LinkError.malformed) { try MediaFrame(wire: Data(good + [0, 0, 0, 9, 1])) }
    }

    @Test func aFrameThatBreaksTheRulesDoesNotEncode() throws {
        #expect(throws: LinkError.malformed) { try frame(keyframe: true).with(parameterSets: []).wire() }
        #expect(throws: LinkError.malformed) { try frame(keyframe: false).with(parameterSets: [Data([1])]).wire() }
        #expect(throws: LinkError.malformed) { try frame(keyframe: false, payload: Data()).wire() }
        #expect(throws: LinkError.malformed) { try frame(keyframe: false, payload: Data([0, 0, 0, 5, 1])).wire() }
        #expect(throws: LinkError.malformed) { try MediaFrame(epoch: 0, seq: 0, keyframe: false, pts: 0, width: 70_000, height: 1, parameterSets: [], payload: avcc(1, 1)).wire() }
    }

    @Test func theLargestFrameStaysUnderTheLinkLimitOnceSealed() throws {
        let big = frame(keyframe: true, payload: Data([0x00, 0x30, 0x00, 0x00]) + Data(repeating: 1, count: 0x30_0000))
        #expect(try big.wire().count + 12 + 16 + 4 < Frame.limit)
    }

    @Test func nonMediaMessagesStayJSONAndRoundTrip() throws {
        let control = LinkMessage.control(try LinkControl(kind: StreamKind.keyframe, KeyframeRequest()))
        for message in [LinkMessage.hello(Hello(version: 1)), .ping(4), .pong(5), control] {
            let wire = try message.wire()
            #expect(wire.first == UInt8(ascii: "{"))
            #expect(try LinkMessage(wire: wire) == message)
        }
    }
}

private extension MediaFrame {
    func with(parameterSets: [Data]) -> MediaFrame {
        var copy = self
        copy.parameterSets = parameterSets
        return copy
    }
}

struct StreamBodyTests {
    private func roundTrip<T: Codable & Equatable>(_ kind: String, _ value: T) throws {
        let control = try LinkControl(kind: kind, value)
        let received = try Wire.decode(LinkControl.self, from: try Wire.encode(control))
        #expect(received.kind == kind)
        #expect(try received.decode(T.self) == value)
    }

    @Test func everyStreamBodyRoundTrips() throws {
        try roundTrip(StreamKind.keyframe, KeyframeRequest())
        try roundTrip(StreamKind.feedback, VideoFeedback(decodedFps: 29.5, dropped: 4, lateMs: 80, lastSeq: 4_000_000_000))
        for tier in VideoTier.allCases { try roundTrip(StreamKind.tier, VideoTierChanged(tier: tier, width: 1280, height: 720, fps: 30)) }
    }

    @Test func everyInputBodyRoundTrips() throws {
        for action in [PointerAction.move, .down, .up, .click, .doubleClick, .rightClick, .scroll] {
            try roundTrip(InputKind.pointer, PointerInput(action: action, x: 0.25, y: 1, dx: 0, dy: -12.5, modifiers: [.command, .shift]))
        }
        try roundTrip(InputKind.key, KeyInput(text: "héllo"))
        for key in [SpecialKey.returnKey, .escape, .tab, .delete, .forwardDelete, .left, .right, .up, .down, .home, .end, .pageUp, .pageDown, .space] {
            try roundTrip(InputKind.key, KeyInput(key: key, modifiers: [.option, .control]))
        }
        try roundTrip(InputKind.controlRequest, ControlRequest(take: true))
        for driver in [ControlDriver.idle, .agent, .phone, .local] { try roundTrip(InputKind.controlState, ControlState(driver: driver, reason: driver == .local ? "keyboard" : nil)) }
    }

    @Test func everyKindStringIsDistinct() {
        let kinds = [ViewKind.start, ViewKind.renew, ViewKind.stop, ViewKind.frame, ViewKind.state, StreamKind.keyframe, StreamKind.feedback, StreamKind.tier,
                     InputKind.pointer, InputKind.key, InputKind.controlRequest, InputKind.controlState]
        #expect(Set(kinds).count == kinds.count)
    }
}

struct MediaSlotTests {
    private func frame(_ seq: UInt32, key: Bool = false) -> MediaFrame {
        MediaFrame(epoch: 0, seq: seq, keyframe: key, pts: UInt64(seq), width: 1, height: 1, parameterSets: key ? [Data([1])] : [], payload: Data([0, 0, 0, 1, 1]))
    }

    @Test func theFirstFrameGoesStraightOut() {
        var slot = MediaSlot()
        #expect(slot.offer(frame(1, key: true)) == .init(send: frame(1, key: true)))
        #expect(slot.inFlight && slot.pending == nil && slot.drops == 0)
    }

    @Test func aNewerFrameReplacesTheOneWaiting() {
        var slot = MediaSlot()
        _ = slot.offer(frame(1, key: true))
        _ = slot.offer(frame(2))
        #expect(slot.offer(frame(3, key: true)) == .init())
        #expect(slot.pending == frame(3, key: true) && slot.drops == 1 && !slot.needsKeyframe)
        #expect(slot.sent() == frame(3, key: true))
        #expect(slot.inFlight && slot.pending == nil)
        #expect(slot.sent() == nil && !slot.inFlight)
    }

    @Test func droppingADeltaFrameNeedsAKeyframeAndSignalsOnce() {
        var slot = MediaSlot()
        _ = slot.offer(frame(1, key: true))
        _ = slot.offer(frame(2))
        #expect(slot.offer(frame(3)) == .init(needsKeyframe: true))
        #expect(slot.needsKeyframe && slot.pending == nil && slot.drops == 2)
        #expect(slot.offer(frame(4)) == .init())
        #expect(slot.drops == 3)
        #expect(slot.sent() == nil)
        #expect(slot.offer(frame(5)) == .init())
        #expect(slot.drops == 4)
    }

    @Test func aKeyframeEndsTheNeedAndGoesOut() {
        var slot = MediaSlot()
        _ = slot.offer(frame(1, key: true))
        _ = slot.offer(frame(2))
        _ = slot.offer(frame(3))
        _ = slot.sent()
        #expect(slot.offer(frame(4, key: true)) == .init(send: frame(4, key: true)))
        #expect(!slot.needsKeyframe)
        #expect(slot.offer(frame(5)) == .init())
        #expect(slot.pending == frame(5))
    }

    @Test func aWaitingKeyframeSurvivesADeltaFrameAndStillNeedsAnotherKeyframe() {
        var slot = MediaSlot()
        _ = slot.offer(frame(1))
        _ = slot.offer(frame(2, key: true))
        #expect(slot.offer(frame(3)) == .init(needsKeyframe: true))
        #expect(slot.pending == frame(2, key: true) && slot.drops == 1)
    }

    @Test func disconnectingForgetsWhatWasHeldAndWantsAKeyframe() {
        var slot = MediaSlot()
        _ = slot.offer(frame(1, key: true))
        _ = slot.offer(frame(2))
        slot.disconnect()
        #expect(!slot.inFlight && slot.pending == nil && slot.needsKeyframe)
        #expect(slot.offer(frame(3)) == .init())
    }
}
