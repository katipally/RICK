import CoreGraphics
import Foundation
import GRDB
import RComputer
import RHome
import Synchronization
import Testing
@testable import RTimeline

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

/// A machine the engine can watch without a screen: the test moves the clock and changes what is "on screen".
private final class World: Sendable {
    struct Fields {
        var now = t0
        var permissions = true
        var permissionChecks = 0
        var front: AppRef? = AppRef(pid: 1, name: "Notes", bundleID: "com.apple.notes")
        var title: String? = "Groceries"
        var text = String(repeating: "milk eggs bread ", count: 10)
        var shade = 100
        var away: String?
        var ocr = ""
        var ocrCalls = 0
        var stillError: ScreenCaptureError?
        var writesStill = true
        var url: String?
        var unreadable = false
        var stills = 0
        var stillsReturned = 0
        /// Runs inside the next still, while the engine is suspended mid-capture, so a test can change the world under it.
        var duringStill: (@Sendable () async -> Void)?
        /// What the engine's window predicate said about each probe window, per still.
        var hides: [Bool] = []
        var settings = { var s = RickSettings(); s.timelineEnabled = true; return s }()
    }

    let fields = Mutex(Fields())

    func set(_ change: (inout Fields) -> Void) { fields.withLock { change(&$0) } }
    func advance(_ seconds: TimeInterval) { set { $0.now += seconds } }

    var sources: CaptureSources {
        CaptureSources(
            now: { self.fields.withLock(\.now) },
            hasPermissions: { self.fields.withLock { $0.permissionChecks += 1; return $0.permissions } },
            frontApp: { self.fields.withLock(\.front) },
            displays: { [1] },
            display: { _ in 1 },
            topWindow: { _ in nil },
            read: { _ in
                self.fields.withLock { f in f.unreadable ? nil : f.front.map { ScreenText(appName: $0.name, bundleID: $0.bundleID, windowTitle: f.title, url: f.url, text: f.text) } }
            },
            still: { _, _, hidesWindow, _, _, file in
                self.fields.withLock { $0.stills += 1; $0.hides = [hidesWindow("com.google.Chrome", "Mail - Incognito"), hidesWindow("com.google.Chrome", "Mail")] }
                if self.fields.withLock(\.writesStill) { try? Data([0]).write(to: file) }
                if let hook = self.fields.withLock({ f in defer { f.duringStill = nil }; return f.duringStill }) { await hook() }
                self.fields.withLock { $0.stillsReturned += 1 }
                if let error = self.fields.withLock(\.stillError) { throw error }
                return Self.image(shade: self.fields.withLock(\.shade))
            },
            probe: { _, _, _, _ in PixelSignature(Self.image(shade: self.fields.withLock(\.shade)))! },
            ocr: { _ in self.fields.withLock { $0.ocrCalls += 1; return $0.ocr } }
        )
    }

    static func image(shade: Int) -> CGImage {
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(gray: CGFloat(shade) / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        return context.makeImage()!
    }
}

private struct Rig {
    let world = World()
    let store: TimelineStore
    let engine: CaptureEngine
    let directory: URL

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        store = TimelineStore(database: try .inMemory(), directory: directory, embedder: nil)
        let world = world
        engine = CaptureEngine(store: store, sources: world.sources, settings: { world.fields.withLock(\.settings) }, away: { world.fields.withLock(\.away) }, ownBundleID: "com.test.rick")
    }

    /// Advances the clock, then captures.
    func capture(_ trigger: CaptureTrigger = .app, after seconds: TimeInterval = 5) async {
        world.advance(seconds)
        await engine.capture(trigger)
    }

    struct Segment: Equatable { var kind: String; var reason: String?; var app: String; var title: String; var start: Int64; var end: Int64 }

    func segments() async throws -> [Segment] {
        try await store.database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT kind, gap_reason, app_name, window_title, start_ts, end_ts FROM segments ORDER BY id").map {
                Segment(kind: $0["kind"], reason: $0["gap_reason"], app: $0["app_name"], title: $0["window_title"], start: $0["start_ts"], end: $0["end_ts"])
            }
        }
    }

    func stillFiles() -> [String] {
        (FileManager.default.enumerator(atPath: directory.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".heic") }
    }

    func urls() async throws -> [String?] {
        try await store.database.writer.read { db in try Row.fetchAll(db, sql: "SELECT url FROM segments WHERE kind = 'normal' ORDER BY id").map { $0["url"] } }
    }

    func frames() async throws -> [(text: String?, source: String)] {
        try await store.database.writer.read { db in try Row.fetchAll(db, sql: "SELECT text, text_source FROM frames ORDER BY id").map { ($0["text"], $0["text_source"]) } }
    }
}

private func ms(_ seconds: TimeInterval) -> Int64 { Int64((t0 + seconds).timeIntervalSince1970 * 1000) }

@Test func framesInTheSameWindowShareOneSegmentAndStoreTextOnce() async throws {
    let rig = try Rig()
    await rig.capture(after: 0)
    await rig.capture()
    rig.world.set { $0.text += "and butter" }
    await rig.capture()
    let segments = try await rig.segments()
    #expect(segments.count == 1 && segments[0].app == "Notes" && segments[0].title == "Groceries")
    #expect(segments[0].start == ms(0) && segments[0].end == ms(10))
    let frames = try await rig.frames()
    #expect(frames.count == 3 && frames[0].text != nil && frames[1].text == nil && frames[2].text?.hasSuffix("butter") == true)
    #expect(frames.allSatisfy { $0.source == "ax" })
}

@Test func aNewAppOrTitleClosesTheSegmentAndOpensAnother() async throws {
    let rig = try Rig()
    await rig.capture(after: 0)
    rig.world.set { $0.title = "Todo" }
    await rig.capture()
    rig.world.set { $0.front = AppRef(pid: 2, name: "Safari", bundleID: "com.apple.Safari"); $0.title = "Apple" }
    await rig.capture()
    let segments = try await rig.segments()
    #expect(segments.map(\.title) == ["Groceries", "Todo", "Apple"])
    #expect(segments[0].end == ms(5) && segments[1].start == ms(5) && segments[2].start == ms(10))
}

@Test func anExcludedAppBecomesAGapAndEndsWhenAnotherAppIsShown() async throws {
    let rig = try Rig()
    await rig.capture(after: 0)
    rig.world.set { $0.settings.timelineExcludedApps = ["com.apple.notes"] }
    await rig.capture()
    await rig.capture()
    rig.world.set { $0.front = AppRef(pid: 2, name: "Mail", bundleID: "com.apple.mail") }
    await rig.capture()
    let segments = try await rig.segments()
    #expect(segments.map(\.kind) == ["normal", "gap", "normal"])
    #expect(segments[1].reason == "excluded" && segments[1].start == ms(5) && segments[1].end == ms(15))
    #expect(try await rig.frames().count == 2)
}

@Test func aPrivateBrowserWindowIsNeverCaptured() async throws {
    let rig = try Rig()
    rig.world.set { $0.front = AppRef(pid: 3, name: "Chrome", bundleID: "com.google.Chrome"); $0.title = "Bank - Incognito" }
    await rig.capture()
    rig.world.set { $0.title = nil }
    await rig.capture()
    #expect(try await rig.segments().map(\.kind) == ["gap"])
    #expect(try await rig.frames().isEmpty)
}

@Test func theEngineHandsTheCaptureAPredicateThatHidesPrivateWindows() async throws {
    let rig = try Rig()
    await rig.capture(after: 0)
    #expect(rig.world.fields.withLock(\.hides) == [true, false])
}

@Test func anUnreadableWindowListSkipsTheFrameWithAnExcludedGapThenResumes() async throws {
    let rig = try Rig()
    await rig.capture(after: 0)
    rig.world.set { $0.stillError = .windows }
    await rig.capture()
    await rig.capture()
    #expect(try await rig.segments().map(\.reason) == [nil, "excluded"])
    #expect(try await rig.frames().count == 1)
    rig.world.set { $0.stillError = nil }
    await rig.capture()
    #expect(try await rig.segments().map(\.kind) == ["normal", "gap", "normal"])
    #expect(try await rig.frames().count == 2)
}

@Test func aBlackFrameFromAStreamingPageIsDroppedAndItsStillRemoved() async throws {
    let rig = try Rig()
    rig.world.set { $0.front = AppRef(pid: 3, name: "Chrome", bundleID: "com.google.Chrome"); $0.title = "Show - Netflix"; $0.url = "https://www.netflix.com/watch/1"; $0.shade = 0 }
    await rig.capture(after: 0)
    #expect(try await rig.frames().isEmpty)
    rig.world.set { $0.shade = 100 }
    await rig.capture()
    #expect(try await rig.frames().count == 1)
}

@Test func blackFramesAreKeptOutsideStreamingContextsAndDarkFramesInside() async throws {
    let rig = try Rig()
    rig.world.set { $0.shade = 0 }
    await rig.capture(after: 0)
    rig.world.set { $0.front = AppRef(pid: 3, name: "Chrome", bundleID: "com.google.Chrome"); $0.title = "Show - Netflix"; $0.url = "https://www.netflix.com/watch/1"; $0.shade = 30 }
    await rig.capture()
    #expect(try await rig.frames().count == 2)
}

@Test func pauseAndLockRecordGapsWithTheirReasons() async throws {
    let rig = try Rig()
    await rig.capture(after: 0)
    rig.world.set { $0.away = "Paused while the screen is locked." }
    await rig.capture()
    rig.world.set { $0.away = nil; $0.settings.timelinePaused = true }
    await rig.capture()
    rig.world.set { $0.settings.timelinePaused = false }
    await rig.capture()
    #expect(try await rig.segments().map(\.reason) == [nil, "locked", "paused", nil])
}

@Test func aRevokedPermissionPausesWithAGapAndResumesWhenTheTickSeesItBack() async throws {
    let rig = try Rig()
    await rig.capture(after: 0)
    rig.world.set { $0.stillError = .permission }
    await rig.capture()
    #expect(try await rig.segments().map(\.reason) == [nil, "permission"])
    rig.world.set { $0.stillError = nil }
    await rig.capture()
    #expect(try await rig.frames().count == 1)
    rig.world.advance(3)
    await rig.engine.tick()
    await rig.capture(.start)
    #expect(try await rig.frames().count == 2)
    #expect(try await rig.segments().map(\.kind) == ["normal", "gap", "normal"])
}

@Test func aLongSilenceBetweenTicksIsRecordedAsAGapAtTheLastTick() async throws {
    let rig = try Rig()
    await rig.capture(after: 0)
    rig.world.advance(3)
    await rig.engine.tick()
    rig.world.advance(3600)
    await rig.engine.tick()
    let segments = try await rig.segments()
    #expect(segments.map(\.kind) == ["normal", "gap"])
    #expect(segments[0].end == ms(3) && segments[1].start == ms(3) && segments[1].end == ms(3603))
}

@Test func thinTextFallsBackToOCRAndAnUnchangedScreenSkipsIt() async throws {
    let rig = try Rig()
    rig.world.set { $0.text = "x"; $0.ocr = "scanned words from the canvas" }
    await rig.capture(after: 0)
    await rig.capture()
    rig.world.set { $0.shade = 200 }
    await rig.capture()
    #expect(rig.world.fields.withLock(\.ocrCalls) == 2)
    let frames = try await rig.frames()
    #expect(frames.map(\.source) == ["ocr", "ocr", "ocr"] && frames[0].text == "scanned words from the canvas" && frames[1].text == nil)
}

@Test func storedTextIsRedacted() async throws {
    let rig = try Rig()
    rig.world.set { $0.text = String(repeating: "invoice paid with 4111 1111 1111 1111 thanks ", count: 3) }
    await rig.capture(after: 0)
    let text = try #require(try await rig.frames().first?.text)
    #expect(text.contains("[redacted]") && !text.contains("4111"))
}

@Test func nothingIsCapturedWhileTimeTravelIsOff() async throws {
    let rig = try Rig()
    rig.world.set { $0.settings.timelineEnabled = false }
    await rig.capture(after: 0)
    #expect(try await rig.segments().isEmpty)
}

// MARK: Regressions

@Test func aPauseThatLandsMidCaptureStoresNoFrameAndLeavesThePausedGapOpen() async throws {
    let rig = try Rig()
    await rig.capture(after: 0)
    let world = rig.world, engine = rig.engine
    world.set { $0.duringStill = { world.set { $0.settings.timelinePaused = true }; await engine.tick() } }
    await rig.capture()
    #expect(try await rig.frames().count == 1)
    #expect(try await rig.segments().map(\.kind) == ["normal", "gap"])
    #expect(try await rig.segments().last?.reason == "paused")
    #expect(rig.stillFiles().count == 1)
}

@Test func aLockOrDisableMidCaptureDropsTheFrameAndItsStill() async throws {
    let rig = try Rig()
    let world = rig.world
    world.set { $0.duringStill = { world.set { $0.away = "Paused while the screen is locked." } } }
    await rig.capture(after: 0)
    world.set { $0.away = nil; $0.duringStill = { world.set { $0.settings.timelineEnabled = false } } }
    await rig.capture()
    #expect(try await rig.frames().isEmpty)
    #expect(try await rig.segments().isEmpty)
    #expect(rig.stillFiles().isEmpty)
}

@Test func aCancelledCaptureWritesNothing() async throws {
    let rig = try Rig()
    let engine = rig.engine
    let task = Task { await engine.capture(.app) }
    task.cancel()
    await task.value
    #expect(try await rig.frames().isEmpty)
    #expect(rig.world.fields.withLock(\.stills) == 0)
    #expect(rig.stillFiles().isEmpty)
}

@Test func stoppingTheRunWaitsForACaptureInFlightAndStoresNothingAfterwards() async throws {
    let rig = try Rig()
    let world = rig.world, engine = rig.engine
    world.set { $0.duringStill = { try? await Task.sleep(for: .milliseconds(400)) } }
    let run = Task { await engine.run(pausedSince: nil) }
    while world.fields.withLock(\.stills) == 0 {
        world.advance(1)
        try await Task.sleep(for: .milliseconds(50))
    }
    run.cancel()
    await run.value
    #expect(world.fields.withLock(\.stillsReturned) == 1)
    try await Task.sleep(for: .milliseconds(600))
    #expect(try await rig.frames().isEmpty)
    #expect(rig.stillFiles().isEmpty)
}

@Test func anUnreadableWindowSkipsTheFrameWithAnExcludedGap() async throws {
    let rig = try Rig()
    rig.world.set { $0.unreadable = true }
    await rig.capture(after: 0)
    #expect(try await rig.frames().isEmpty && rig.world.fields.withLock(\.stills) == 0)
    #expect(try await rig.segments().map(\.reason) == ["excluded"])
    rig.world.set { $0.unreadable = false }
    await rig.capture()
    #expect(try await rig.segments().map(\.kind) == ["gap", "normal"])
}

@Test func addressesAreStoredWithoutCredentialsQueryOrFragmentAndTitlesAreRedacted() async throws {
    let rig = try Rig()
    rig.world.set { $0.url = "https://user:pw@example.com/reset?token=abc123#frag"; $0.title = "Order 4111 1111 1111 1111" }
    await rig.capture(after: 0)
    #expect(try await rig.urls() == ["https://example.com/reset"])
    #expect(try await rig.segments().first?.title == "Order [redacted]")
}

@Test func aBlackedOutVideoEndsAMachineGapAndDoesNotRetriggerCaptureEveryTick() async throws {
    let rig = try Rig()
    rig.world.set { $0.front = AppRef(pid: 3, name: "Chrome", bundleID: "com.google.Chrome"); $0.title = "Show - Netflix"; $0.url = "https://www.netflix.com/watch/1" }
    await rig.capture(after: 0)
    rig.world.set { $0.away = "Paused while the screen is locked." }
    await rig.capture()
    rig.world.set { $0.away = nil; $0.shade = 0 }
    await rig.capture(.start)
    #expect(try await rig.segments().map(\.reason) == [nil, "locked", "excluded"])
    let stills = rig.world.fields.withLock(\.stills)
    for _ in 0..<3 {
        rig.world.advance(3)
        await rig.engine.tick()
    }
    rig.world.advance(1)
    await rig.engine.fire()
    #expect(rig.world.fields.withLock(\.stills) == stills)
    #expect(try await rig.frames().count == 1)
}

@Test func aStillThatWasNotWrittenStoresNoFrame() async throws {
    let rig = try Rig()
    rig.world.set { $0.writesStill = false }
    await rig.capture()
    #expect(try await rig.frames().isEmpty)
    #expect(try await rig.segments().filter { $0.kind == "normal" }.isEmpty)
    rig.world.set { $0.writesStill = true }
    await rig.capture()
    #expect(try await rig.frames().count == 1)
    #expect(rig.stillFiles().count == 1)
}

@Test func theStuckHookGetsOnlyRedactedTextOfStoredFrames() async throws {
    let rig = try Rig()
    let world = rig.world
    let seen = Mutex<[FrameObservation]>([])
    let engine = CaptureEngine(store: rig.store, sources: world.sources, settings: { world.fields.withLock(\.settings) }, away: { nil }, ownBundleID: "com.test.rick", onText: { frame in seen.withLock { $0.append(frame) } })
    world.set { $0.text = "card 4111 1111 1111 1111\nerror: boom" }
    world.advance(5)
    await engine.capture(.app)
    let first = try #require(seen.withLock { $0.first })
    #expect(first.text.contains("[redacted]") && !first.text.contains("4111") && first.text.contains("error: boom"))
    #expect(first.bundleID == "com.apple.notes" && first.appName == "Notes" && first.time == t0 + 5)
    let stored = try await rig.store.database.writer.read { try Int64.fetchOne($0, sql: "SELECT id FROM frames") }
    #expect(first.frameID == stored)
    world.set { $0.settings.timelineExcludedApps = ["com.apple.notes"] }
    world.advance(5)
    await engine.capture(.app)
    #expect(seen.withLock { $0.count } == 1)
}

// MARK: Idle cost

@Test func probesBackOffWhileTheScreenIsStillAndSnapBackOnAnyTrigger() async throws {
    let rig = try Rig()
    let world = rig.world, engine = rig.engine
    await rig.capture(after: 0)
    var waits: [TimeInterval] = []
    for _ in 0..<5 {
        world.advance(1)
        await engine.tick()
        waits.append(await engine.probeWait)
    }
    #expect(waits == [6, 12, 15, 15, 15])
    await engine.note(.click)
    #expect(await engine.probeWait == 3)
    world.advance(1)
    await engine.tick()
    await engine.tick()
    #expect(await engine.probeWait == 12)
    world.set { $0.shade = 200 }
    world.advance(1)
    await engine.tick()
    #expect(await engine.probeWait == 3)
}

@Test func theIdleFallbackDoesNotEndTheBackoff() async throws {
    let rig = try Rig()
    let world = rig.world, engine = rig.engine
    await rig.capture(after: 0)
    for _ in 0..<2 {
        world.advance(15)
        await engine.tick()
    }
    #expect(await engine.probeWait == 12)
}

@Test func grantsAreAskedOncePerTTLAndAgainAfterACaptureIsRefused() async throws {
    let rig = try Rig()
    let world = rig.world, engine = rig.engine
    await rig.capture(after: 0)
    for _ in 0..<8 {
        world.advance(3)
        await engine.tick()
    }
    #expect(world.fields.withLock(\.permissionChecks) == 2)
    world.set { $0.permissions = false }
    world.advance(3)
    await engine.tick()
    #expect(world.fields.withLock(\.permissionChecks) == 2)
    world.set { $0.stillError = .permission }
    await rig.capture()
    world.advance(3)
    await engine.tick()
    #expect(world.fields.withLock(\.permissionChecks) == 3)
    #expect(try await rig.segments().last?.reason == "permission")
    world.set { $0.permissions = true; $0.stillError = nil }
    world.advance(3)
    await engine.tick()
    #expect(world.fields.withLock(\.permissionChecks) == 4)
}

@Test func windowEntriesNeedNoRunningAppAndKeepOnlyOrdinarySizedOnScreenWindows() {
    func window(pid: Int32, layer: Int = 0, alpha: Double = 1, size: CGFloat = 400) -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha, kCGWindowName as String: "w\(pid)",
         kCGWindowBounds as String: CGRect(x: 10, y: 20, width: size, height: size).dictionaryRepresentation]
    }
    let entries = Screens.entries(from: [window(pid: 2_000_000), window(pid: 3, layer: 25), window(pid: 4, alpha: 0), window(pid: 5, size: 30), window(pid: 6)])
    #expect(entries.map(\.pid) == [2_000_000, 6])
    #expect(entries[0].title == "w2000000" && entries[0].bounds == CGRect(x: 10, y: 20, width: 400, height: 400))
}

@Test func theFrontAppComesFromTheLastActivationAndFallsBackWhenNoneWasSeen() {
    let app = AppRef(pid: 4242, name: "Notes", bundleID: "com.apple.notes")
    FrontApp.set(app)
    #expect(FrontApp.current() == app)
    FrontApp.set(nil)
    #expect(FrontApp.current() != app)
}
