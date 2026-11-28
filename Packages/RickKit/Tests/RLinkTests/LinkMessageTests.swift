import Foundation
import Testing
@testable import RLink

struct FrameTests {
    @Test func framesSplitAcrossManyPushesReassemble() throws {
        let payloads = [Data("a".utf8), Data(repeating: 7, count: 3000), Data("z".utf8)]
        let stream = payloads.map(Frame.encode).reduce(Data(), +)
        var decoder = FrameDecoder(maxLength: Frame.limit)
        var got: [Data] = []
        for start in stride(from: 0, to: stream.count, by: 5) { got += try decoder.push(stream[start..<min(start + 5, stream.count)]) }
        #expect(got == payloads)
    }

    @Test func manyFramesInOnePushAllComeOut() throws {
        var decoder = FrameDecoder(maxLength: 100)
        let stream = (0..<50).map { Frame.encode(Data([UInt8($0)])) }.reduce(Data(), +)
        #expect(try decoder.push(stream).map(Array.init) == (0..<50).map { [UInt8($0)] })
    }

    @Test func aFrameCutAfterCompleteOnesKeepsItsStartWhileTheBufferIsTrimmed() throws {
        var decoder = FrameDecoder(maxLength: Frame.limit)
        let first = Data(repeating: 1, count: 40), second = Data(repeating: 2, count: 500), third = Data(repeating: 3, count: 7)
        let stream = [first, second, third].map(Frame.encode).reduce(Data(), +)
        let cut = 4 + first.count + 4 + 100
        #expect(try decoder.push(stream.prefix(cut)) == [first])
        #expect(try decoder.push(stream.dropFirst(cut).prefix(300)).isEmpty)
        #expect(try decoder.push(stream.dropFirst(cut + 300)) == [second, third])
        #expect(try decoder.push(Frame.encode(first)) == [first])
    }

    @Test func aHalfHeaderWaitsForTheRest() throws {
        var decoder = FrameDecoder()
        #expect(try decoder.push(Data([0, 0])).isEmpty)
        #expect(try decoder.push(Data([0, 1, 9])) == [Data([9])])
    }

    @Test func aZeroLengthFrameIsAnEmptyFrame() throws {
        var decoder = FrameDecoder()
        #expect(try decoder.push(Frame.encode(Data())) == [Data()])
    }

    @Test func beforeTheHandshakeFinishesAFrameOverFourKiBIsRefusedFromItsHeader() throws {
        var decoder = FrameDecoder()
        #expect(throws: LinkError.oversized) { try decoder.push(Data([0, 0, 0x10, 0x01])) }
        var exact = FrameDecoder()
        #expect(try exact.push(Frame.encode(Data(count: Frame.handshakeLimit))).count == 1)
    }

    @Test func afterAdmissionTheLimitRisesAndStillHasACeiling() throws {
        var decoder = FrameDecoder()
        decoder.maxLength = Frame.limit
        #expect(try decoder.push(Frame.encode(Data(count: Frame.handshakeLimit + 1))).count == 1)
        #expect(throws: LinkError.oversized) { try decoder.push(Data([0x00, 0x40, 0x00, 0x01])) }
    }
}

struct LinkControlTests {
    private struct Body: Codable, Equatable { var text: String }

    @Test func anUnknownKindStillDecodesSoTheReceiverCanIgnoreIt() throws {
        let future = LinkMessage.control(LinkControl(kind: "kind-from-a-later-version", body: Data("{\"anything\":[1,2]}".utf8)))
        let decoded = try LinkMessage(wire: try future.wire())
        #expect(decoded == future)
    }

    @Test func aBodyRoundTripsThroughItsKind() throws {
        let control = try LinkControl(kind: "note", Body(text: "hi"))
        let decoded = try Wire.decode(LinkControl.self, from: try Wire.encode(control))
        #expect(try decoded.decode(Body.self) == Body(text: "hi") && decoded.kind == "note")
    }

    @Test func aBodyOfTheWrongShapeIsMalformed() {
        #expect(throws: LinkError.malformed) { try LinkControl(kind: "note", body: Data("[]".utf8)).decode(Body.self) }
    }
}

struct LinkTrustTests {
    @Test func aPhoneWithoutTheSecretAndKeyGetsNil() throws {
        #expect(try LinkTrust.phone(mac: UUID().uuidString) == nil)
    }
}
