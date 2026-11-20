import Foundation
import FoundationModels
import os
import Testing
@testable import RChat
@testable import RTools

@Generable private struct ProbeArguments { @Guide(description: "What to look for") var query: String; var limit: Int? }

/// Counts how often its schema is read, which is once per encode.
private struct SchemaReads: Tool, SchemaVariant {
    let name: String
    let description: String
    var schemaVariant = 0
    let reads: OSAllocatedUnfairLock<Int>
    var parameters: GenerationSchema { reads.withLock { $0 += 1 }; return ProbeArguments.generationSchema }
    func call(arguments: ProbeArguments) async throws -> String { "" }
}

private func cpuSeconds() -> Double {
    var time = timespec()
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
    return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
}

@Test func aToolSchemaIsEncodedOnceHoweverManyTurnsAskItsCost() {
    let reads = OSAllocatedUnfairLock(initialState: 0), name = "probe-\(UUID().uuidString)"
    let costs = (0..<100).map { _ in ToolSchema.bytes(of: SchemaReads(name: name, description: "Finds things.", reads: reads)) }
    #expect(Set(costs).count == 1 && costs[0] > 1)
    #expect(reads.withLock { $0 } == 1, "100 freshly built copies of one tool encoded its schema once")
}

@Test func costingTheSameToolsAgainEncodesNothingTheSecondTime() {
    let reads = OSAllocatedUnfairLock(initialState: 0), prefix = UUID().uuidString
    let tools: [any Tool] = (0..<20).map { SchemaReads(name: "\(prefix)-\($0)", description: "Finds things.", reads: reads) }
    let first = tools.map { ToolSchema.bytes(of: $0) }
    #expect(reads.withLock { $0 } == 20)
    let second = tools.map { ToolSchema.bytes(of: $0) }
    #expect(reads.withLock { $0 } == 20 && first == second)
}

@Test func twoToolsThatDifferOnlyInTheirSchemaVariantAreCostedSeparately() {
    let reads = OSAllocatedUnfairLock(initialState: 0), name = "variant-\(UUID().uuidString)"
    var a = SchemaReads(name: name, description: "Same.", reads: reads), b = a
    a.schemaVariant = 1; b.schemaVariant = 2
    _ = (ToolSchema.bytes(of: a), ToolSchema.bytes(of: b), ToolSchema.bytes(of: a), ToolSchema.bytes(of: b))
    #expect(reads.withLock { $0 } == 2)
}

@Test func theSchemaTextIsWhatAFreshEncodeGives() throws {
    let tool = SchemaReads(name: "text-\(UUID().uuidString)", description: "Finds things.", reads: OSAllocatedUnfairLock(initialState: 0))
    #expect(ToolSchema.bytes(of: tool) == (try JSONEncoder().encode(tool.parameters)).count)
}

@Test func lookingACostUpIsMuchCheaperThanEncodingItAgain() {
    let reads = OSAllocatedUnfairLock(initialState: 0), prefix = UUID().uuidString
    let tools: [any Tool] = (0..<20).map { SchemaReads(name: "\(prefix)-\($0)", description: String(repeating: "Finds things. ", count: 20), reads: reads) }
    for tool in tools { _ = ToolSchema.bytes(of: tool) }
    func cpu(_ rounds: Int, _ body: () -> Void) -> Double {
        let start = cpuSeconds()
        for _ in 0..<rounds { body() }
        return cpuSeconds() - start
    }
    let uncached = cpu(500) { for tool in tools { _ = (try? JSONEncoder().encode(tool.parameters).count) ?? 0 } }
    let cached = cpu(500) { for tool in tools { _ = ToolSchema.bytes(of: tool) } }
    #expect(cached / uncached < 0.2, "cached \(cached)s over uncached \(uncached)s")
}
