import Foundation
import FoundationModels
import Testing
@testable import RChat

@Generable private struct ProbeArguments: Sendable {
    @Guide(description: "Unused") var text: String
}

private struct ProbeTool: Tool {
    let name = "probe"
    let description = "Fixture"
    let outcome: @Sendable () throws -> String
    func call(arguments: ProbeArguments) async throws -> String { try outcome() }
}

private let arguments = ProbeArguments(text: "x")

@Test func aFailingToolReturnsAReadableResultInsteadOfThrowing() async throws {
    let tool = RecoveringTool(base: ProbeTool { throw SoftFailure("The selected app has no visible window on this Space.") }, ledger: ToolFailureLedger())
    let result = try await tool.call(arguments: arguments)
    #expect(result.hasPrefix("probe failed: The selected app has no visible window on this Space."))
    #expect(result.contains("try a different approach"))
}

@Test func aLongErrorIsBoundedAndCarriesNoStackTrace() async throws {
    let tool = RecoveringTool(base: ProbeTool { throw SoftFailure(String(repeating: "e", count: 5_000)) }, ledger: ToolFailureLedger())
    let result = try await tool.call(arguments: arguments)
    #expect(result.count < 600)
}

@Test func cancellationAndDeclinesStillEndTheRun() async {
    let cancelled = RecoveringTool(base: ProbeTool { throw CancellationError() }, ledger: ToolFailureLedger())
    await #expect(throws: CancellationError.self) { _ = try await cancelled.call(arguments: arguments) }
    let declined = RecoveringTool(base: ProbeTool { throw ChatError.declined("No") }, ledger: ToolFailureLedger())
    await #expect(throws: ChatError.declined("No")) { _ = try await declined.call(arguments: arguments) }
}

@Test func aToolFailingRepeatedlyIsPausedWithoutRunningAgainAndSuccessResetsTheCount() async throws {
    let runs = Counter()
    let ledger = ToolFailureLedger()
    let failing = RecoveringTool(base: ProbeTool { runs.bump(); throw SoftFailure("down") }, ledger: ledger)
    for _ in 0..<ToolFailureLedger.limit { _ = try await failing.call(arguments: arguments) }
    let paused = try await failing.call(arguments: arguments)
    #expect(runs.value == ToolFailureLedger.limit)
    #expect(paused.contains("Do not call it again"))

    let flaky = Counter()
    let fresh = ToolFailureLedger()
    let tool = RecoveringTool(base: ProbeTool { flaky.bump(); if flaky.value % 3 != 0 { throw SoftFailure("flaky") }; return "ok" }, ledger: fresh)
    for _ in 0..<9 { _ = try await tool.call(arguments: arguments) }
    #expect(flaky.value == 9, "a success between failures keeps the tool available")
}

private struct PictureProbe: Tool {
    let name = "look"
    let description = "Fixture"
    let fails: Bool
    func call(arguments: ProbeArguments) async throws -> PictureResult {
        if fails { throw SoftFailure("down") }
        return PictureResult("ok")
    }
}

@Test func aToolWhoseOutputHasPicturesAlsoGetsFailureAndPausedTextAsItsResult() async throws {
    let tool = RecoveringTool(base: PictureProbe(fails: true), ledger: ToolFailureLedger())
    for _ in 0..<ToolFailureLedger.limit { #expect(try await tool.call(arguments: arguments).text.hasPrefix("look failed: down")) }
    let paused = try await tool.call(arguments: arguments)
    #expect(paused.text.contains("Do not call it again") && paused.images.isEmpty)
}

@Test func wrappingKeepsEachToolsDefinition() {
    let wrapped = RecoveringTools.wrap([ProbeTool { "ok" }])
    #expect(wrapped.map(\.name) == ["probe"] && wrapped.first?.description == "Fixture")
}

@Test func aToolFailureThatReachesTheBannerIsNotBlamedOnTheModel() {
    let error = LanguageModelSession.ToolCallError(tool: ProbeTool { "ok" }, underlyingError: SoftFailure("No window."))
    let text = ChatError.explaining(error, stage: "generate a response").errorDescription ?? ""
    #expect(text.contains("probe tool failed") && text.contains("No window.") && !text.contains("local model"))
    let model = ChatError.explaining(LanguageModelError.rateLimited(.init(resetDate: nil, debugDescription: "x")), stage: "generate a response")
    #expect(model.errorDescription?.contains("rate limiting") == true)
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}
