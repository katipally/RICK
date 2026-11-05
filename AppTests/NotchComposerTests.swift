@testable import Rick
import AppKit
import Observation
import RChat
import RHome
import RStore
import SwiftUI
import XCTest

@MainActor
final class NotchComposerTests: XCTestCase {
    func testTheDropIsHeavyAtFirstThenAcceleratesAndLandsWithAnOvershoot() {
        let travel = DropCurve.travel
        XCTAssertEqual(RickMotion.Dictation.drop, 0.5, accuracy: 0.03)
        XCTAssertEqual(travel(0), 0)
        XCTAssertLessThan(travel(0.3), 0.15, "the first part of the clock covers a small part of the way")
        let shares = stride(from: 0.0, through: 1, by: 0.002).map(travel)
        XCTAssertGreaterThan(shares.max() ?? 0, 1.02)
        XCTAssertLessThan(shares.max() ?? 0, 1.1)
        XCTAssertEqual(travel(1), 1, accuracy: 0.001)
        let speeds = zip(shares, shares.dropFirst()).map { $1 - $0 }
        XCTAssertGreaterThan(speeds.max() ?? 0, 2 * (1 / Double(speeds.count)), "it moves at twice the average speed once it emerges")
    }

    func testTheCloseIsQuickerThanTheDrop() {
        XCTAssertEqual(RickMotion.Dictation.retract, 0.4, accuracy: 0.03)
        XCTAssertLessThan(RickMotion.Dictation.retract, RickMotion.Dictation.drop)
    }

    func testThePillStartsBehindTheNotchAndRestsAtTheDropGap() {
        let tucked = DropPose(progress: 0), rest = DropPose(progress: 1)
        for height in [NotchMetrics.composerButton, 80] {
            XCTAssertLessThan(tucked.top(height: height) + height, -DropPose.tuck / 2, "the whole pill is well behind the notch's bottom edge")
            XCTAssertEqual(rest.top(height: height), NotchMetrics.dropGap)
            XCTAssertGreaterThan(DropPose(progress: 0.85).top(height: height), NotchMetrics.dropGap, "it overshoots")
        }
    }

    func testTheNeckIsThickWhileTheDropHangsThenThinsAndLetsGoBeforeTheBlackFades() {
        // What drops from a closed notch is a status pill; the taller composer only rides out of the open panel.
        for height in [NotchMetrics.pillHeight, RickSize.pillMark + 2 * RickSpacing.sm] {
            let necks = stride(from: 0.0, through: 1, by: 0.01).map { DropPose(progress: $0).neck(height: height) }
            XCTAssertEqual(necks.first, 1)
            XCTAssertEqual(necks.last, 0)
            XCTAssertEqual(zip(necks, necks.dropFirst()).filter { $1 > $0 + 1e-9 }.count, 0, "it only ever thins")
            XCTAssertLessThan(DropPose(progress: DropPose.snapped).neck(height: height), 0.35, "\(height)")
        }
        XCTAssertEqual(DropPose(progress: DropPose.snapped).black, 1, "the pill is still black when the neck lets go")
    }

    func testTheBlackFadesToGlassFromTheSnapToTheLandingAndTheContentWaitsForGlass() {
        let poses = stride(from: 0.0, through: 1, by: 0.01).map { DropPose(progress: $0) }
        XCTAssertEqual(poses.first?.black, 1)
        XCTAssertEqual(poses.last?.black, 0)
        XCTAssertEqual(zip(poses, poses.dropFirst()).filter { $1.black > $0.black }.count, 0)
        XCTAssertEqual(zip(poses, poses.dropFirst()).filter { $1.content < $0.content }.count, 0)
        XCTAssertEqual(poses.first?.content, 0)
        XCTAssertEqual(poses.last?.content, 1)
        for pose in poses where pose.content > 0 { XCTAssertLessThan(pose.black, 0.2, "content shows once it is mostly glass") }
    }

    func testTheWidthStaysInsideTheNotchWhileTuckedAndIsFullAtRest() {
        let rest = CGSize(width: 420, height: NotchMetrics.composerButton), notch: CGFloat = 185
        XCTAssertLessThanOrEqual(DropPose(progress: 0).size(rest: rest, notch: notch).width, notch)
        XCTAssertLessThanOrEqual(DropPose(progress: 0.5).size(rest: rest, notch: notch).width, notch)
        XCTAssertEqual(DropPose(progress: 1).size(rest: rest, notch: notch), rest)
    }

    func testThePillStretchesWhilePullingAndSquashesOnlyPastRest() {
        let height = NotchMetrics.composerButton
        XCTAssertEqual(DropPose(progress: 0).scale(height: height).y, 1)
        XCTAssertGreaterThan(DropPose(progress: 0.6).scale(height: height).y, 1)
        XCTAssertLessThan(DropPose(progress: 0.6).scale(height: height).x, 1)
        XCTAssertEqual(DropPose(progress: 1).scale(height: height).y, 1)
        XCTAssertLessThan(DropPose(progress: 0.86).scale(height: height).y, 1)
        XCTAssertGreaterThan(DropPose(progress: 0.86).scale(height: height).x, 1)
        XCTAssertLessThan(DropPose(progress: 0.6).scale(height: 200).y, 1.05, "a tall card stretches by a few points, not a fifth of its height")
    }

    func testTheGooIsBlackOnATransparentCanvasAndDrawsNothingAtRest() throws {
        func render(_ progress: Double) -> CGImage? {
            let renderer = ImageRenderer(content: DropGoo(progress: progress, notch: CGSize(width: 185, height: 32), pill: CGSize(width: 420, height: 36)))
            renderer.scale = 1
            return renderer.cgImage
        }
        let mid = NSBitmapImageRep(cgImage: try XCTUnwrap(render(0.6)))
        let corners = [(0, 0), (mid.pixelsWide - 1, 0), (0, mid.pixelsHigh - 1), (mid.pixelsWide - 1, mid.pixelsHigh - 1)]
        for (x, y) in corners { XCTAssertEqual(mid.colorAt(x: x, y: y)?.alphaComponent ?? 1, 0, "outside the liquid the canvas stays clear") }
        var opaque = 0
        for x in stride(from: 0, to: mid.pixelsWide, by: 2) { for y in stride(from: 0, to: mid.pixelsHigh, by: 2) {
            guard let color = mid.colorAt(x: x, y: y), color.alphaComponent > 0.01 else { continue }
            XCTAssertLessThan(color.usingColorSpace(.sRGB)?.brightnessComponent ?? 1, 0.01, "the liquid is pure black")
            if color.alphaComponent > 0.99 { opaque += 1 }
        } }
        XCTAssertGreaterThan(opaque, 200)
        XCTAssertNil(render(1), "nothing is mounted at rest")
    }

    private func walker() -> ComposerDetach { ComposerDetach() }

    func testPressMountsAtZeroThenDropsToRest() async {
        let detach = walker()
        detach.go(true, reduceMotion: false)
        XCTAssertTrue(detach.showing)
        await eventually("mounted") { detach.visible }
        await eventually("dropped") { detach.progress == 1 }
    }

    func testPressThenReleaseMidDropRetractsFromWhereItIs() async {
        let detach = walker()
        detach.go(true, reduceMotion: false)
        await eventually("dropping") { detach.progress == 1 }
        detach.go(false, reduceMotion: false)
        XCTAssertFalse(detach.showing)
        await eventually("retracting") { detach.progress == 0 }
        XCTAssertTrue(detach.visible, "stays mounted while it retracts")
        await eventually("gone", timeout: .seconds(1)) { !detach.visible }
    }

    func testQuickReleaseBeforeItMovesNeverLeavesItMounted() async {
        let detach = walker()
        detach.go(true, reduceMotion: false)
        detach.go(false, reduceMotion: false)
        await eventually("gone", timeout: .seconds(1)) { !detach.visible }
        XCTAssertEqual(detach.progress, 0)
    }

    func testRePressDuringRetractTurnsBackAround() async throws {
        let detach = walker()
        detach.go(true, reduceMotion: false)
        await eventually("dropped") { detach.progress == 1 }
        detach.go(false, reduceMotion: false)
        await eventually("retracting") { detach.progress == 0 }
        detach.go(true, reduceMotion: false)
        await eventually("dropping again") { detach.progress == 1 }
        try await Task.sleep(for: .seconds(RickMotion.Dictation.retract + 0.1))
        XCTAssertTrue(detach.visible, "the cancelled retract must not unmount it")
        XCTAssertTrue(detach.showing)
    }

    func testAnyInterruptedSequenceEndingInReleaseUnmounts() async {
        for gaps in [[0, 20, 60], [50, 50, 120, 10], [0, 0, 0], [100, 200, 40, 80, 300]] {
            let detach = walker()
            var show = true
            for gap in gaps {
                detach.go(show, reduceMotion: false)
                show.toggle()
                try? await Task.sleep(for: .milliseconds(gap))
            }
            detach.go(false, reduceMotion: false)
            await eventually("\(gaps) must end unmounted", timeout: .seconds(1)) { !detach.visible }
            XCTAssertFalse(detach.showing)
            XCTAssertEqual(detach.progress, 0)
        }
    }

    func testReduceMotionRetractHidesAfterAShortFade() async {
        let detach = walker()
        detach.go(true, reduceMotion: true)
        await eventually { detach.progress == 1 }
        detach.go(false, reduceMotion: true)
        await eventually { detach.progress == 0 }
        await eventually("faded", timeout: .seconds(1)) { !detach.visible }
    }

    func testResetIsImmediateAndLeavesNothingPending() async throws {
        let detach = walker()
        detach.go(true, reduceMotion: false)
        await eventually { detach.visible }
        detach.reset()
        XCTAssertFalse(detach.visible)
        XCTAssertEqual(detach.progress, 0)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(detach.visible)
        XCTAssertEqual(detach.progress, 0, "a cancelled press must not drop")
    }

    func testPillKeepsItsWidthWhenThereIsRoomAndNeverGoesNegative() {
        let composer = PillFit.maxWidth(layoutWidth: 544)
        XCTAssertEqual(NotchComposer.pillWidth(in: composer), composer - 2 * (NotchMetrics.composerButton + NotchMetrics.composerGap))
        XCTAssertEqual(NotchComposer.pillWidth(in: 456), 456 - 2 * (NotchMetrics.composerButton + NotchMetrics.composerGap))
        XCTAssertEqual(NotchComposer.pillWidth(in: 10), NotchMetrics.composerButton)
    }

    func testButtonsSitCloseToThePillWithoutChangingTheComposerWidth() {
        XCTAssertEqual(NotchMetrics.composerGap, RickSpacing.xs)
        XCTAssertEqual(PillFit.maxWidth(layoutWidth: 544), 504)
        XCTAssertLessThan(NotchMetrics.composerRestSpacing, 2 * NotchMetrics.composerGap)
    }

    func testCanvasHoldsTheFloatingComposerAndItsShadow() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        let reach = vm.restingSize.height + NotchMetrics.dropGap + NotchMetrics.trayHeight + NotchMetrics.shadowPadding
        XCTAssertGreaterThanOrEqual(vm.windowSize.height, reach)
        XCTAssertGreaterThanOrEqual(vm.windowSize.width, PillFit.maxWidth(layoutWidth: 544) + 2 * NotchMetrics.shadowPadding)
    }
}

@MainActor @Observable
private final class PillDriver { var state = PillState.composer }

private struct Harness: View {
    let driver: PillDriver
    let chat: ChatStore
    var body: some View {
        NotchComposer(chat: chat, voice: nil, state: driver.state, width: 504)
            .padding(20)
            .frame(width: 560, height: 120)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
    }
}

@MainActor
final class PillClockFuzzTests: XCTestCase {
    func testStatusPillNeverEndsInvisibleAfterInterruptedChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-fuzz-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        chat.beginWorking()
        let driver = PillDriver()
        let host = NSHostingView(rootView: Harness(driver: driver, chat: chat))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 120)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        func lit() throws -> Int {
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            var count = 0
            for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.redComponent + c.greenComponent + c.blueComponent > 1.5 { count += 1 }
            } }
            return count
        }

        let states: [PillState] = [.composer, .thinking, .working, .writing, .listening(stop: true), .done]
        var generator = SystemRandomNumberGenerator()
        for run in 0..<8 {
            var trail: [PillState] = []
            for _ in 0..<Int.random(in: 3...7, using: &generator) {
                let next = states.randomElement(using: &generator) ?? .thinking
                trail.append(next); driver.state = next
                try await Task.sleep(for: .milliseconds([10, 40, 80, 95, 130, 200].randomElement(using: &generator) ?? 50))
            }
            driver.state = .thinking
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertGreaterThan(try lit(), 20, "run \(run) after \(trail) left the pill with nothing visible")
        }
    }
}
