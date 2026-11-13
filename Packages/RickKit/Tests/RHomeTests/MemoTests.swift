import Foundation
import Testing
@testable import RHome

@Test func aRepeatedKeyComputesOnce() {
    let memo = Memo<String, Int>(limit: 10)
    var runs = 0
    for _ in 0..<100 { #expect(memo.value(for: "a", { runs += 1; return 42 }) == 42) }
    #expect(runs == 1 && memo.misses == 1 && memo.hits == 99 && memo.count == 1)
}

@Test func passingTheLimitForgetsEverythingBeforeStoring() {
    let memo = Memo<Int, Int>(limit: 3)
    for key in 0..<3 { _ = memo.value(for: key) { key } }
    #expect(memo.count == 3)
    _ = memo.value(for: 3) { 3 }
    #expect(memo.count == 1)
    _ = memo.value(for: 0) { 0 }
    #expect(memo.misses == 5)
}

@Test func aThrowingComputeIsNotStored() {
    struct Boom: Error {}
    let memo = Memo<Int, Int>(limit: 3)
    #expect(throws: Boom.self) { try memo.value(for: 1) { throw Boom() } }
    #expect(memo.count == 0)
    #expect(memo.value(for: 1) { 5 } == 5)
}

@Test func removeAllForgetsTheValues() {
    let memo = Memo<Int, Int>(limit: 3)
    _ = memo.value(for: 1) { 1 }
    memo.removeAll()
    #expect(memo.count == 0)
}

@Test func concurrentLookupsAgreeAndStayBounded() async {
    let memo = Memo<Int, Int>(limit: 8)
    let total = await withTaskGroup(of: Int.self) { group in
        for worker in 0..<8 {
            group.addTask {
                var right = 0
                for n in 0..<2_000 {
                    let key = (n + worker) % 12
                    if memo.value(for: key, { key * 2 }) == key * 2 { right += 1 }
                }
                return right
            }
        }
        return await group.reduce(0, +)
    }
    #expect(total == 16_000)
    #expect(memo.hits + memo.misses == 16_000 && memo.count <= 8)
}
