import AppKit
import Testing
@testable import RChat
@testable import RComputer

@Test func commandShortcutsUseTheKeyTheLayoutPutsTheLetterOnAndFallBackToUS() throws {
    let us = try #require(ComputerKeys.command("v", layout: nil))
    #expect(us.code == 9 && us.flags == .maskCommand && us.modifiers == [ComputerKeys.command])
    #expect(try #require(ComputerKeys.command("a", layout: nil)).code == 0)
    #expect(ComputerKeys.command("q", layout: nil) == nil, "no layout and no US position means no chord")
    let dvorak = KeyboardKeymap { code, _, _ in code == 40 ? "v" : nil }
    #expect(try #require(ComputerKeys.command("v", layout: dvorak)).code == 40)
    let needsShift = KeyboardKeymap { code, shift, _ in code == 40 && shift ? "v" : nil }
    let chord = try #require(ComputerKeys.command("v", layout: needsShift))
    #expect(chord.flags == [.maskCommand, .maskShift] && chord.modifiers.map(\.code) == [55, KeyboardKeymap.shiftCode])
}

@Test func aReusedPidIsProbedAgainButTheSameProcessIsNot() {
    var probed: [pid_t: WebEnablement.Stamp] = [:]
    let first = WebEnablement.Stamp(seconds: 100, microseconds: 1), relaunch = WebEnablement.Stamp(seconds: 200, microseconds: 1)
    #expect(SystemComputerBackend.claim(7, first, in: &probed))
    #expect(!SystemComputerBackend.claim(7, first, in: &probed))
    #expect(SystemComputerBackend.claim(7, relaunch, in: &probed), "same pid, new process")
    #expect(!SystemComputerBackend.claim(7, nil, in: &probed), "a process with no readable start time is gone")
}

@Test func screenshotsScaleToTheModelBudgetWithoutUpscaling() throws {
    #expect(ImageBudget.maxPixels(contextSize: 16_384) > ImageBudget.maxPixels(contextSize: 4_096))
    #expect(ImageBudget.maxPixels(contextSize: 0) > 0)
    let fitted = ImageBudget.fit(width: 5_760, height: 3_240, maxPixels: 800_000)
    #expect(fitted.width * fitted.height <= 800_000)
    #expect(abs(Double(fitted.width) / Double(fitted.height) - 16.0 / 9.0) < 0.01)
    #expect(ImageBudget.fit(width: 400, height: 300, maxPixels: 800_000) == (400, 300))
    let context = try #require(CGContext(data: nil, width: 2_000, height: 1_000, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    let small = ImageBudget.downscale(image, maxPixels: 200_000)
    #expect(small.width * small.height <= 200_000 && small.width == small.height * 2)
    #expect(ImageBudget.downscale(image, maxPixels: .max).width == 2_000)
}

@Test @MainActor func oneBudgetSpendsItsCallsThenRefuses() throws {
    let budget = ComputerBudget(calls: 2)
    try budget.spend(); try budget.spend()
    #expect(budget.exhausted)
    #expect(throws: ChatError.self) { try budget.spend() }
}

@Test @MainActor func theComputerClockStartsAtTheFirstSpendAndTheBudgetFitsInsideTheTurn() throws {
    let idle = ComputerBudget(calls: 10, time: .zero)
    #expect(!idle.exhausted && !idle.expired, "time before the first computer call is not charged")
    try idle.spend()
    #expect(idle.expired && idle.exhausted)
    #expect(throws: ChatError.self) { try idle.spend() }
    #expect(ComputerBudget.callLimit == 150 && ComputerBudget.timeLimit == .seconds(30 * 60))
    var turn = TurnBudget.standard
    turn.lengthen()
    #expect(ComputerBudget.timeLimit < turn.wallClock && ComputerBudget.callLimit * 2 <= turn.toolCalls && ComputerBudget.callLimit * 2 <= turn.rounds)
    #expect(WorkerRole.mac.budget.toolCalls < ComputerBudget.callLimit && WorkerRole.mac.budget.wallClock < ComputerBudget.timeLimit)
}

@Test @MainActor func anExhaustedBudgetTellsTheModelToReportWhatIsDoneVerifiedAndLeft() throws {
    let budget = ComputerBudget(calls: 1)
    try budget.spend()
    do { try budget.spend(); Issue.record("The second call must be refused") } catch {
        #expect(error.localizedDescription.contains("1 calls") && error.localizedDescription.contains("Report what is done, what you verified and what is left"))
    }
}
