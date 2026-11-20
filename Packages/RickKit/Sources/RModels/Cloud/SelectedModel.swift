import Foundation

/// The one model the person picked. Nothing selects it for them and nothing replaces it when it fails.
public enum SelectedModel: Hashable, Sendable {
    /// Apple's on-device model: chat only, since its window is too small for tools.
    case apple
    /// Apple's Private Cloud Compute, which needs an entitlement Apple grants on request.
    case pcc
    case cloud(CloudProvider, id: String)

    /// `apple`, `pcc`, or `provider:model`. Nil for anything else, a provider without a model included.
    public init?(setting: String) {
        switch setting {
        case "apple": self = .apple
        case "pcc": self = .pcc
        default:
            let parts = setting.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, !parts[1].isEmpty, let provider = CloudProvider(rawValue: parts[0]) else { return nil }
            self = .cloud(provider, id: parts[1])
        }
    }

    public var setting: String {
        switch self {
        case .apple: "apple"
        case .pcc: "pcc"
        case .cloud(let provider, let id): "\(provider.rawValue):\(id)"
        }
    }

    /// How the person knows the model, in a sentence about where a reply ran or failed.
    public var name: String {
        switch self {
        case .apple: String(localized: "Apple on-device model", bundle: .module, comment: "Names the selected model in a sentence")
        case .pcc: String(localized: "Apple Private Cloud Compute", bundle: .module, comment: "Names the selected model in a sentence")
        case .cloud(let provider, let id): "\(id) (\(provider.company))"
        }
    }

    /// Whether a prompt sent to this model is processed off this Mac.
    public var leavesMac: Bool { self != .apple }

    public var provider: CloudProvider? { if case .cloud(let provider, _) = self { provider } else { nil } }
}

/// What the selected model can do. Rick never asks a model for what it cannot do and never moves the request to one that can.
public struct ModelCapabilities: Sendable, Equatable {
    /// Rick's tools need this much room beside the conversation; a smaller window is chat only.
    public static let minimumToolWindow = 32_000
    public var window: Int
    public var vision: Bool
    /// False only when the model is known not to call tools. A server that does not say is asked and refused honestly.
    public var tools: Bool
    /// False when `window` is only an assumption because the provider did not report one; an assumed window never makes a model chat only.
    public var windowKnown: Bool

    public init(window: Int, vision: Bool, tools: Bool = true, windowKnown: Bool = true) { self.window = window; self.vision = vision; self.tools = tools; self.windowKnown = windowKnown }

    public var canUseTools: Bool { tools && (!windowKnown || window >= Self.minimumToolWindow) }

    /// Said once per turn when the model can only chat. Nil when it can act.
    public var chatOnlyNotice: String? {
        canUseTools ? nil : String(localized: "This model can’t use tools", bundle: .module, comment: "Banner shown when the selected model can only chat, because it has no tool calling or its window is too small")
    }
}
