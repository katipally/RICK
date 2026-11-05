import Foundation
import RChat

extension JSONValue {
    static func int(_ value: Int) -> JSONValue { .number(Double(value)) }
    static func rect(_ rect: CGRect) -> JSONValue {
        .object(["x": .number(rect.minX), "y": .number(rect.minY), "width": .number(rect.width), "height": .number(rect.height)])
    }
}

/// Typed reads of a call's arguments, so a dispatch line says what it needs and not how it is spelled on the wire.
struct ComputerArguments: Sendable {
    let values: [String: JSONValue]
    init(_ values: [String: JSONValue]) { self.values = values }

    func string(_ key: String) -> String? { values[key]?.string }
    func int(_ key: String) -> Int? { values[key]?.integer }
    func double(_ key: String) -> Double? { values[key]?.double }
    func bool(_ key: String) -> Bool? { if case .bool(let flag)? = values[key] { flag } else { nil } }
    func strings(_ key: String) -> [String]? { values[key]?.array?.compactMap(\.string) }
    var session: String { string("session") ?? "" }
    var pid: pid_t? { int("pid").map { pid_t($0) } }
}

/// Replies in the wire shape the helper's MCP server returned: `content` blocks, `structuredContent`, `isError`.
/// A refusal means nothing was sent; any other error may have partly run, which `ActionReport` tells the model.
enum ComputerReply {
    static func success(_ text: String, _ data: [String: JSONValue] = [:], images: [Data] = []) -> JSONValue {
        make(text, data, error: false, images: images)
    }

    static func failure(_ text: String, _ data: [String: JSONValue] = [:]) -> JSONValue { make(text, data, error: true) }

    /// `next` names the tool to call to recover, in the helper's `next_call` form.
    static func refusal(_ code: String, _ message: String, next: String? = nil, _ extra: [String: JSONValue] = [:]) -> JSONValue {
        var data = extra
        data["status"] = .string("refused")
        data["effect"] = .string("refused")
        data["code"] = .string(code)
        data["hint"] = .string(message)
        data["refusal"] = .object(["code": .string(code), "message": .string(message)])
        if let next { data["next_call"] = .object(["tool": .string(next)]) }
        return make(message, data, error: true)
    }

    /// An input call: `effect` is the helper's tri-state (`confirmed`, `unverifiable`, `suspected_noop`, `partial`).
    static func action(_ text: String, effect: String, route: String = "accessibility", delivery: String = "background",
                       evidence: [String] = [], _ extra: [String: JSONValue] = [:]) -> JSONValue {
        var data = extra
        data["effect"] = .string(effect)
        data["route"] = .string(route)
        data["delivery"] = .object(["mode": .string(delivery)])
        if !evidence.isEmpty { data["evidence"] = .array(evidence.map { .object(["kind": .string($0)]) }) }
        return make(text, data, error: false)
    }

    static func pngBlock(_ png: Data) -> JSONValue {
        .object(["type": .string("image"), "data": .string(png.base64EncodedString()), "mimeType": .string("image/png")])
    }

    private static func make(_ text: String, _ data: [String: JSONValue], error: Bool, images: [Data] = []) -> JSONValue {
        let blocks = images.map(pngBlock) + [.object(["type": .string("text"), "text": .string(text)])]
        var reply: [String: JSONValue] = ["content": .array(blocks), "isError": .bool(error)]
        if !data.isEmpty { reply["structuredContent"] = .object(data) }
        return .object(reply)
    }
}
