import Foundation
import FoundationModels
import RChat

@Generable struct WindowDOMVerificationArguments: Sendable {
    var targetID: String
    var tabID: String
    @Guide(description: "Exact expected HTTP(S) page URL, including path and query; redirects must be observed first") var expectedURL: String
    @Guide(description: "url, title, name, or checked. No absence claims or credential values") var attribute: String
    @Guide(description: "For name/checked, exact accessible name from inspect; otherwise empty") var name: String
    @Guide(description: "For name/checked, exact DOM accessibility role from inspect; otherwise empty") var role: String
    @Guide(description: "Literal expected string, or true/false for checked") var expected: String
}

struct WindowDOMVerificationTool: Tool, ReadOnlyCall {
    let name = "verify_window_dom"
    let description = "Read a fresh complete snapshot of an exactly bound tab and test a page URL/title, visible element name, or checkbox state. Never sends input. Requires the exact expected page URL and a unique named role for element checks. A matching URL/title does not prove saving or sending."
    let session: WindowDOMSession
    func call(arguments: WindowDOMVerificationArguments) async throws -> TaskVerificationReceipt {
        try await session.verify(arguments)
    }
}

enum WindowDOMStateReader {
    static func read(_ args: WindowDOMVerificationArguments, response: JSONValue, bundleID: String) throws -> TaskVerificationReceipt {
        guard args.expected.count <= 2000, args.name.count <= 399, args.role.count <= 80,
              let url = URL(string: args.expectedURL), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil, args.expectedURL.count <= 2000 else {
            throw SoftFailure("Use a bounded exact HTTP(S) page URL without embedded credentials and a bounded expected value.")
        }
        guard response["target_id"] == .string(args.targetID), response["tab_id"] == .string(args.tabID),
              response["snapshot"]?["format"] == .string("semantic_v2"),
              response["snapshot"]?["complete"] == .bool(true),
              let snapshotID = response["snapshot"]?["id"]?.string, !snapshotID.isEmpty,
              response["page"]?["url"] == .string(args.expectedURL) else {
            throw SoftFailure("Verification needs a fresh complete snapshot of this exact tab at the expected URL. Observe redirects, partial trees or changed pages before continuing.")
        }
        let actual: String
        let target: String
        switch args.attribute {
        case "url": actual = args.expectedURL; target = "page"
        case "title":
            guard let title = response["page"]?["title"]?.string, title.count <= 2000 else {
                throw SoftFailure("No bounded page title was returned.")
            }
            actual = title; target = "page"
        case "name", "checked":
            guard !args.name.isEmpty, !args.role.isEmpty, args.expected.count <= 399,
                  !ComputerSafety.isPasswordLike(text: args.name),
                  let actions = response["refs"]?.array, let content = response["content_refs"]?.array,
                  actions.count + content.count <= 4000 else {
                throw SoftFailure("Use one exact non-credential name and role from a complete semantic snapshot.")
            }
            var seen: Set<String> = []
            let rows = try (actions + content).filter { row in
                guard let ref = row["ref"]?.string, ref.hasPrefix(snapshotID + ":"), seen.insert(ref).inserted else {
                    throw SoftFailure("The browser returned duplicate or mismatched snapshot refs.")
                }
                return row["name"] == .string(args.name) && row["role"] == .string(args.role)
            }
            guard rows.count == 1, let row = rows.first,
                  row["visibility"] == .string("in_viewport"), row["states"]?["protected"] != .bool(true) else {
                throw SoftFailure("Exactly one visible non-secure matching element is required.")
            }
            if args.attribute == "checked" {
                guard ["checkbox", "switch", "radio"].contains(args.role), ["true", "false"].contains(args.expected),
                      case .bool(let checked) = row["states"]?["checked"] else {
                    throw SoftFailure("A Boolean checked state from a checkbox, switch or radio is required.")
                }
                actual = checked ? "true" : "false"
            } else { actual = args.name }
            target = args.role + ": " + args.name
        default: throw SoftFailure("Use url, title, name or checked; absence and credential-value checks are unsupported.")
        }
        return TaskVerificationReceipt(bundleID: bundleID, target: target, role: args.role,
            attribute: args.attribute, expected: args.expected, actual: actual, satisfied: actual == args.expected,
            observedAt: .now, source: "window_dom", context: "Tab \(args.tabID) at \(args.expectedURL)")
    }
}
