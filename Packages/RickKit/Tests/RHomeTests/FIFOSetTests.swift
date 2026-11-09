import Testing
@testable import RHome

@Test func aFIFOSetKeepsInsertionOrderAndIgnoresDuplicates() {
    var set = FIFOSet(["b", "a", "b"])
    set.insert("c", limit: 10)
    set.insert("a", limit: 10)
    #expect(set.elements == ["b", "a", "c"] && set.count == 3 && set.contains("a") && !set.contains("z"))
}

@Test func aFIFOSetEvictsTheOldestOneAtATimePastItsLimit() {
    var set = FIFOSet()
    for number in 0..<250 { set.insert("fact \(number)", limit: 100) }
    #expect(set.count == 100 && set.elements.first == "fact 150" && set.elements.last == "fact 249")
    #expect(set.contains("fact 249") && !set.contains("fact 149"))
    set.insert("fact 249", limit: 100)
    #expect(set.elements.first == "fact 150")
}

@Test func aFIFOSetLoadedAboveItsLimitShrinksOnTheNextInsertAndEqualsByContents() {
    var set = FIFOSet((0..<5).map(String.init))
    set.insert("5", limit: 3)
    #expect(set.elements == ["3", "4", "5"])
    #expect(set == ["3", "4", "5"] && set != ["5", "4", "3"])
    set.insert("6", limit: 0)
    #expect(set.elements == ["6"])
}
