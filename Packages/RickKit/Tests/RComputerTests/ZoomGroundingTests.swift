import CoreGraphics
import Foundation
import RCore
import Testing
@testable import RComputer

@MainActor
@Suite struct ZoomGroundingTests {
    private final class Log {
        var drawn: [BoardItem] = [], glides: [CGPoint] = [], erased = 0, asked: [ZoomRequest] = []
        var onBoard = true
    }

    private let screens = [CGRect(x: 0, y: 0, width: 1_440, height: 900), CGRect(x: 1_440, y: -200, width: 2_560, height: 1_440)]
    private static func picture(_ side: Int) -> CGImage {
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }

    // MARK: Crop and answer

    @Test func theCropIsASquareAroundTheGuessSlidIntoItsDisplay() {
        #expect(ZoomGrounding.region(around: CGPoint(x: 700, y: 400), in: screens) == CGRect(x: 540, y: 240, width: 320, height: 320))
        #expect(ZoomGrounding.region(around: CGPoint(x: 5, y: 5), in: screens) == CGRect(x: 0, y: 0, width: 320, height: 320), "a corner slides inward")
        #expect(ZoomGrounding.region(around: CGPoint(x: 1_439, y: 899), in: screens) == CGRect(x: 1_120, y: 580, width: 320, height: 320), "stays on its own display, not across the seam")
        #expect(ZoomGrounding.region(around: CGPoint(x: 3_990, y: 1_230), in: screens) == CGRect(x: 3_680, y: 920, width: 320, height: 320), "a second display at a negative origin")
        #expect(ZoomGrounding.region(around: CGPoint(x: 100, y: 50), in: [CGRect(x: 0, y: 0, width: 200, height: 150)]) == CGRect(x: 0, y: 0, width: 200, height: 150), "never larger than a small display")
        #expect(ZoomGrounding.region(around: CGPoint(x: 5_000, y: 400), in: screens)?.maxX == 4_000, "a guess off every display uses the nearest")
        #expect(ZoomGrounding.region(around: CGPoint(x: 1, y: 1), in: []) == nil)
        #expect(ZoomGrounding.region(around: CGPoint(x: Double.nan, y: 1), in: screens) == nil)
    }

    @Test func anAnswerIsAPixelPairInsideTheCropMappedBackToGlobalPoints() {
        let crop = ZoomGrounding.Crop(image: Self.picture(640), region: CGRect(x: 540, y: 240, width: 320, height: 320))
        #expect(ZoomGrounding.point(in: "320,160", crop: crop) == CGPoint(x: 700, y: 320), "native pixels at twice the points")
        #expect(ZoomGrounding.point(in: "x=64, y=640", crop: crop) == CGPoint(x: 572, y: 560))
        #expect(ZoomGrounding.point(in: "none", crop: crop) == nil)
        #expect(ZoomGrounding.point(in: "", crop: crop) == nil)
        #expect(ZoomGrounding.point(in: "641,10", crop: crop) == nil, "outside the picture")
        #expect(ZoomGrounding.point(in: "10", crop: crop) == nil)
        #expect(ZoomGrounding.point(in: "1,2,3", crop: crop) == nil)
        #expect(ZoomGrounding.point(in: "It is near 100 and 200 but I am not sure about the rest of this long answer", crop: crop) == nil, "strict and short")
    }

    @Test func thePromptQuotesWhatItAsksForAsData() {
        let prompt = ZoomGrounding.prompt(for: ZoomRequest(note: "Save \"it\"", sentence: "Click the Save button.", guess: .zero), pixels: CGSize(width: 640, height: 640))
        #expect(prompt.contains("640 by 640") && prompt.contains(#"a mark labeled "Save \"it\"""#) && prompt.contains(#""Click the Save button.""#))
        #expect(ZoomGrounding.prompt(for: ZoomRequest(note: nil, sentence: nil, guess: .zero), pixels: CGSize(width: 1, height: 1)).contains("just told to look at"))
    }

    // MARK: One side call

    private func grounding(sees: Bool = true, crop: Bool = true, answer: @escaping @Sendable (String) async throws -> String, timeout: Duration = .seconds(5), log: Log) -> ZoomGrounding {
        ZoomGrounding(sees: { sees }, displays: { screens }, capture: { region in log.drawn.append(BoardItem(kind: .label, anchor: .rect(region))); return crop ? .init(image: Self.picture(640), region: region) : nil },
                      ask: { _, prompt in try await answer(prompt) }, timeout: timeout)
    }

    @Test func aSeeingModelIsAskedOnceAndItsAnswerBecomesAGlobalPoint() async {
        let log = Log()
        let zoom = grounding(answer: { _ in "320,320" }, log: log)
        let found = await zoom.locate(ZoomRequest(note: "Save", sentence: nil, guess: CGPoint(x: 700, y: 400)))
        #expect(found == CGPoint(x: 700, y: 400))
        #expect(log.drawn.count == 1, "one capture")
    }

    @Test func noVisionNoCropNoAnswerOrATimeoutAllLeaveTheFirstMarkAlone() async {
        let request = ZoomRequest(note: "Save", sentence: nil, guess: CGPoint(x: 700, y: 400))
        let blind = Log()
        #expect(await grounding(sees: false, answer: { _ in "1,1" }, log: blind).locate(request) == nil)
        #expect(blind.drawn.isEmpty, "a model that cannot see gets no capture")
        let noCrop = Log()
        #expect(await grounding(crop: false, answer: { _ in "1,1" }, log: noCrop).locate(request) == nil)
        #expect(await grounding(answer: { _ in "none" }, log: Log()).locate(request) == nil)
        struct Refused: Error {}
        #expect(await grounding(answer: { _ in throw Refused() }, log: Log()).locate(request) == nil)
        let slow = ContinuousClock.now
        #expect(await grounding(answer: { _ in try await Task.sleep(for: .seconds(30)); return "1,1" }, timeout: .milliseconds(60), log: Log()).locate(request) == nil)
        #expect(ContinuousClock.now - slow < .seconds(5), "the limit ends the wait")
    }

    // MARK: In a reply

    private func rig(zoom: @escaping (ZoomRequest) async -> CGPoint?, log: Log, found: [String: CGRect] = [:]) -> ShowTell {
        let region = CGRect(x: 100, y: 50, width: 800, height: 600)
        let tell = ShowTell(find: { found[$0] }, glide: { log.glides.append($0) }, draw: { log.drawn += $0 }, erase: { log.erased += 1 }, displays: { screens }, zoom: { log.asked.append($0); return await zoom($0) }, onBoard: { _ in log.onBoard }, walking: { false })
        tell.arm(GlanceFrame(jpeg: Data(), region: region, pixelSize: CGSize(width: 1_600, height: 1_200), pid: 1), controls: nil)
        return tell
    }

    /// Everything here runs on the main actor, so yielding lets each ready cue and zoom run. A test that waits carries a time limit, so a regression fails instead of hanging.
    private func settle(_ done: () -> Bool) async {
        while !done() { await Task.yield() }
    }

    /// Gives a cue or zoom that wrongly kept going ample turns to show it; a correct one has nothing left to do, so this never decides a pass by chance.
    private func drain() async {
        for _ in 0..<200 { await Task.yield() }
    }

    private let bare = ReplyCue(action: .point, target: .pixel(x: 400, y: 300, display: nil), note: "Save", at: 0)

    @Test(.timeLimit(.minutes(1))) func aBareGuessIsRefinedAndTheMarkAndCursorMoveThere() async {
        let log = Log()
        let tell = rig(zoom: { _ in CGPoint(x: 333, y: 222) }, log: log)
        tell.receive(bare, sentence: "Click Save.")
        await settle { log.drawn.count == 2 }
        #expect(log.asked == [ZoomRequest(note: "Save", sentence: "Click Save.", guess: CGPoint(x: 300, y: 200))])
        #expect(log.drawn.count == 2 && log.drawn[1].id == log.drawn[0].id && log.drawn[1].anchor == .point(CGPoint(x: 333, y: 222)) && log.drawn[1].text == "Save", "replaces the first mark")
        #expect(log.glides == [CGPoint(x: 300, y: 200), CGPoint(x: 333, y: 222)])
    }

    @Test(.timeLimit(.minutes(1))) func noRefinementKeepsTheFirstMarkAsItWas() async {
        let log = Log()
        let tell = rig(zoom: { _ in nil }, log: log)
        tell.receive(bare)
        await settle { !log.asked.isEmpty }
        await drain()
        #expect(log.drawn.count == 1 && log.glides.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aMarkOnAControlOrALabelIsNeverZoomedAndAReplyAsksAtMostTwice() async {
        let log = Log()
        let tell = rig(zoom: { _ in nil }, log: log, found: ["Save": CGRect(x: 10, y: 10, width: 50, height: 20)])
        tell.receive(ReplyCue(action: .point, target: .text("Save"), at: 0))
        for _ in 0..<4 { tell.receive(bare) }
        await settle { log.drawn.count == 5 }
        await drain()
        #expect(log.asked.count == 2, "found by label: no question; four guesses: two questions")
        tell.arm(GlanceFrame(jpeg: Data(), region: CGRect(x: 100, y: 50, width: 800, height: 600), pixelSize: CGSize(width: 1_600, height: 1_200), pid: 1), controls: nil)
        tell.receive(bare)
        await settle { log.drawn.count == 6 }
        await drain()
        #expect(log.asked.count == 3, "a new reply has its own two")
    }

    @Test(.timeLimit(.minutes(1))) func aZoomThatFinishesAfterTheInkWasClearedDrawsNothing() async {
        let log = Log()
        let gate = AsyncStream<Void>.makeStream()
        let tell = rig(zoom: { _ in for await _ in gate.stream { break }; return CGPoint(x: 5, y: 5) }, log: log)
        tell.receive(bare)
        await settle { !log.asked.isEmpty }
        log.onBoard = false
        gate.continuation.yield()
        await drain()
        #expect(log.drawn.count == 1, "the pill cleared the first mark, so it is not brought back")

        let again = Log()
        let second = rig(zoom: { _ in for await _ in gate.stream { break }; return CGPoint(x: 5, y: 5) }, log: again)
        second.receive(bare)
        await settle { !again.asked.isEmpty }
        second.receive(ReplyCue(action: .clear, at: 0))
        await settle { again.erased == 1 }
        gate.continuation.yield()
        await drain()
        #expect(again.drawn.count == 1, "a [clear] after the guess also wins")
    }

    @Test(.timeLimit(.minutes(1))) func armingForANewReplyDropsTheLastRepliesZoomAndLeavesItsInkAlone() async {
        let log = Log()
        let gate = AsyncStream<Void>.makeStream()
        let tell = rig(zoom: { _ in for await _ in gate.stream { break }; return CGPoint(x: 5, y: 5) }, log: log)
        tell.receive(bare)
        await settle { !log.asked.isEmpty }
        tell.arm(GlanceFrame(jpeg: Data(), region: CGRect(x: 100, y: 50, width: 800, height: 600), pixelSize: CGSize(width: 1_600, height: 1_200), pid: 1), controls: nil)
        gate.continuation.yield()
        await drain()
        #expect(log.drawn.count == 1 && log.erased == 0, "the old guess stays and the late zoom draws nothing")
    }

    @Test(.timeLimit(.minutes(1))) func cuesAreMadeInTheOrderTheyCameEvenWhenOneIsSlowToFind() async {
        let log = Log()
        let gate = AsyncStream<Void>.makeStream()
        let tell = ShowTell(find: { label in if label == "Slow" { for await _ in gate.stream { break } }; return CGRect(x: label == "Slow" ? 1 : 2, y: 0, width: 10, height: 10) },
                            glide: { log.glides.append($0) }, draw: { log.drawn += $0 }, erase: { log.erased += 1 }, displays: { screens }, walking: { false })
        tell.receive(ReplyCue(action: .point, target: .text("Slow"), at: 0))
        tell.receive(ReplyCue(action: .point, target: .text("Fast"), at: 0))
        tell.receive(ReplyCue(action: .clear, at: 0))
        await drain()
        #expect(log.drawn.isEmpty && log.erased == 0, "nothing is placed ahead of the slow cue")
        gate.continuation.yield()
        await settle { log.erased == 1 }
        #expect(log.drawn.map { if case .rect(let rect) = $0.anchor { rect.minX } else { -1 } } == [1, 2])
        #expect(log.erased == 1 && log.glides.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func stoppingDropsTheCuesStillWaiting() async {
        let log = Log()
        let gate = AsyncStream<Void>.makeStream()
        let tell = ShowTell(find: { _ in for await _ in gate.stream { break }; return CGRect(x: 1, y: 1, width: 5, height: 5) },
                            glide: { log.glides.append($0) }, draw: { log.drawn += $0 }, erase: { log.erased += 1 }, displays: { screens }, walking: { false })
        tell.receive(ReplyCue(action: .point, target: .text("A"), at: 0))
        tell.receive(ReplyCue(action: .point, target: .text("B"), at: 0))
        tell.stop()
        gate.continuation.yield()
        await drain()
        #expect(log.drawn.count <= 1, "at most the one that was already being found")
    }
}
