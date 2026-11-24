import Foundation
import RChat
import RCore

/// A driver result as the loop reads it: one line of JSON verdict, then the driver's text, with its screenshots beside.
/// The loop finds a macOS prompt that needs the person by `effect` "refused" and `error_code` "system_prompt", which the driver calls `security_prompt_protected`.
/// What a result says beside its verdict, which changes the next step but is no error, goes in `note`.
enum DriverRender {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    static func picture(_ result: JSONValue) -> PictureResult {
        let content = result["content"]?.array ?? []
        let text = content.compactMap { $0["type"]?.string == "text" ? $0["text"]?.string : nil }.joined(separator: "\n")
        let images = content.compactMap { item -> ImageSource? in
            guard item["type"]?.string == "image", let data = item["data"]?.string else { return nil }
            return ImageSource(mediaType: item["mimeType"]?.string ?? "image/png", base64Data: data)
        }
        return PictureResult(line(fields(of: result)) + "\n" + read(text, result["structuredContent"]), images: images)
    }

    /// `get_window_state` heads its text with `size=WxH`, the screenshot's pixels, which a model reads as the window's frame. Say what it is, give the frame in points,
    /// and add the reason the driver left only in `structuredContent` when the tree came back degraded.
    private static func read(_ text: String, _ structured: JSONValue?) -> String {
        func points(_ key: String) -> Int? {
            guard case .number(let value)? = structured?["window_bounds"]?[key], value.isFinite else { return nil }
            return Int(value.rounded())
        }
        var text = text
        let readHeader = /(window_id=\d+ pid=\d+) size=(\d+)x(\d+)/
        let box = ["x", "y", "width", "height"].compactMap(points)
        let frame = box.count == 4 ? " window_frame=\(box[0]),\(box[1]) \(box[2])x\(box[3]) points" : ""
        text.replace(readHeader, maxReplacements: 1) { "\($0.output.1) screenshot=\($0.output.2)x\($0.output.3)px (not the window size)\(frame)" }
        if let reason = structured?["degraded_reason"]?.string { text += "\ndegraded: " + reason }
        return text
    }

    static func refusal(_ refusal: DriverRefusal) -> PictureResult {
        verdict(effect: "refused", summary: refusal.message, code: refusal.code)
    }

    /// Whether a call worked: it errored, was refused or failed nowhere in its verdict.
    static func succeeded(_ result: JSONValue) -> Bool {
        result["isError"] != .bool(true) && !["refused", "failed", "cancelled"].contains(fields(of: result)["effect"]?.string)
    }

    /// `result` with one more line of text, which the model reads after the driver's own and which changes no verdict.
    static func noting(_ line: String, in result: JSONValue) -> JSONValue {
        var fields = result.object ?? [:]
        fields["content"] = .array((result["content"]?.array ?? []) + [.object(["type": .string("text"), "text": .string(line)])])
        return .object(fields)
    }

    /// A verdict Rick makes itself, in the shape of the driver's.
    static func verdict(effect: String, summary: String, code: String? = nil) -> PictureResult {
        var fields: [String: JSONValue] = ["effect": .string(effect), "summary": .string(summary)]
        if let code { fields["error_code"] = .string(code) }
        return PictureResult(line(fields) + "\n" + summary)
    }

    /// The verdict's `effect` and, when there is one, `error_code`.
    static func fields(of result: JSONValue) -> [String: JSONValue] {
        let structured = result["structuredContent"]
        let code = structured?["error"]?["code"]?.string ?? structured?["refusal"]?["code"]?.string ?? structured?["code"]?.string
        let failed = result["isError"] == .bool(true)
        let promptBlocked = code == "security_prompt_protected"
        let clamp = code.flatMap { DriverToolNames.clamped.contains($0) ? $0 : nil }
        // verify_state has no effect, only a status of satisfied, unsatisfied or unknown.
        let checked = structured?["status"]?.string.flatMap { ["satisfied", "unsatisfied", "unknown"].contains($0) ? $0 : nil }
        var fields: [String: JSONValue] = [
            "effect": .string(promptBlocked ? "refused" : structured?["effect"]?.string ?? checked ?? (structured?["refusal"] != nil ? "refused" : failed ? "failed" : "read")),
        ]
        if let code = promptBlocked ? "system_prompt" : code, clamp == nil { fields["error_code"] = .string(code) }
        if let note = clamp ?? note(of: result, structured, effect: fields["effect"]?.string) { fields["note"] = .string(note) }
        if let summary = structured?["summary"]?.string { fields["summary"] = .string(summary) }
        return fields
    }

    /// A size the app held a frame to (the call worked, and says so first in its text), a press the driver cannot see in Electron web content, or an AX error on a press that was confirmed anyway.
    private static func note(of result: JSONValue, _ structured: JSONValue?, effect: String?) -> String? {
        if let reason = structured?["unverifiable_reason"]?.string { return reason }
        if effect == "confirmed", let code = structured?["ax_error"]?.int { return "ax_error \(code)" }
        let text = (result["content"]?.array ?? []).lazy.compactMap { $0["text"]?.string }.first ?? ""
        return DriverToolNames.clamped.first { text.hasPrefix($0 + ":") }
    }

    private static func line(_ fields: [String: JSONValue]) -> String {
        (try? String(data: encoder.encode(JSONValue.object(fields)), encoding: .utf8)) ?? "{}"
    }
}
