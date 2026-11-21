import Foundation
import os
import RChat
@testable import RComputer

/// A stand-in for the driver: it answers every tool call with `reply` (a whole driver result as JSON) or, without one, with a confirmed echo of the call and one picture.
/// With `hold`, a call stays open until it is cancelled, as a real one does when the driver is slow.
final class FakeBackend: CuaDriverBackend {
    private let reply: JSONValue?
    private let hold: Bool
    private let counts = OSAllocatedUnfairLock(initialState: (cancels: 0, stops: 0))
    init(reply: String? = nil, hold: Bool = false) {
        self.reply = reply.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        self.hold = hold
    }

    var cancels: Int { counts.withLock { $0.cancels } }
    var stops: Int { counts.withLock { $0.stops } }

    func call(name: String, arguments: JSONValue) async throws -> JSONValue {
        if hold { try await Task.sleep(for: .seconds(60)) }
        if let reply { return reply }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let echo = name + " " + String(decoding: try encoder.encode(arguments), as: UTF8.self)
        return .object(["content": .array([.object(["type": .string("text"), "text": .string(echo)]), .object(["type": .string("image"), "data": .string("QUJD"), "mimeType": .string("image/png")])]),
                        "structuredContent": .object(["effect": .string("confirmed")])])
    }

    func cancel() async { counts.withLock { $0.cancels += 1 } }
    func stop() async { counts.withLock { $0.stops += 1 } }
}

func withFakeDriver(reply: String? = nil, isolation: isolated (any Actor)? = #isolation, _ body: (CuaDriverHost) async throws -> Void) async throws {
    try await body(CuaDriverHost(backend: FakeBackend(reply: reply)))
}
