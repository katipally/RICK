import Foundation

/// Distinct strings in insertion order. Membership is O(1); inserting past `limit` evicts the oldest in O(1) amortized, since the dead prefix of `order` is compacted only once it is half the array.
public struct FIFOSet: Sendable, Equatable, ExpressibleByArrayLiteral {
    private var order: [String]
    private var head = 0
    private var members: Set<String>

    public init(_ elements: [String] = []) {
        order = []
        members = []
        for element in elements where members.insert(element).inserted { order.append(element) }
    }

    public init(arrayLiteral elements: String...) { self.init(elements) }

    public var elements: [String] { Array(order[head...]) }
    public var count: Int { members.count }
    public func contains(_ element: String) -> Bool { members.contains(element) }

    public mutating func insert(_ element: String, limit: Int) {
        guard members.insert(element).inserted else { return }
        order.append(element)
        while members.count > max(limit, 1) {
            members.remove(order[head])
            head += 1
        }
        if head * 2 >= order.count { order.removeFirst(head); head = 0 }
    }

    public static func == (lhs: FIFOSet, rhs: FIFOSet) -> Bool { lhs.elements == rhs.elements }
}
