import Foundation
import RChat

protocol CUACalling: Sendable {
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue
    func close() async
}

/// Reads the computer driver's replies: refusal codes, success checks and window frames.
enum CUADesktopDriver {
    /// Where a refusal puts its code: `refusal.code` for token refusals, `code` for most errors, `error.code` on a refused action result.
    static func refusalCode(_ result: JSONValue) -> String? {
        let data = result["structuredContent"]
        return data?["refusal"]?["code"]?.string ?? data?["code"]?.string ?? data?["error"]?["code"]?.string
    }

    static func requireSuccess(_ result: JSONValue) throws {
        let data = result["structuredContent"]
        guard result["isError"] != .bool(true), data?["effect"] != .string("refused"),
              data?["status"] != .string("refused"), data?["refusal"] == nil else {
            let reason = result["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: " ") ?? "Computer driver refused the operation."
            throw SoftFailure(String(reason.prefix(600)))
        }
        guard data?["delivery"]?["mode"] != .string("foreground") else {
            throw SoftFailure("The driver reported foreground delivery. Background control stopped; inspect the current state.")
        }
    }

    static func frame(_ value: JSONValue?) -> CGRect? {
        guard let x = value?["x"]?.double, let y = value?["y"]?.double,
              let width = (value?["width"] ?? value?["w"])?.double, let height = (value?["height"] ?? value?["h"])?.double,
              [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

extension JSONValue {
    var double: Double? { if case .number(let value) = self { value } else { nil } }
    var integer: Int? {
        guard let value = double, value.isFinite, value.rounded() == value,
              value > Double(Int.min), value < Double(Int.max) else { return nil }
        return Int(value)
    }
}
