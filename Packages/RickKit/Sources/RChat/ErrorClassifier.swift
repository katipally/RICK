import Foundation
import FoundationModels
import os

/// A failed provider call, for backends that speak HTTP. `message` is the provider's own words with any credential already removed.
public struct HTTPFailure: Error, LocalizedError, Equatable {
    public var status: Int
    public var retryAfter: Duration?
    public var message: String
    /// The provider's machine-readable error code or type, such as `insufficient_quota`, when it sent one.
    public var code: String?
    public init(status: Int, retryAfter: Duration? = nil, message: String = "", code: String? = nil) { self.status = status; self.retryAfter = retryAfter; self.message = message; self.code = code }

    /// The wait a reply asks for, as delta-seconds (fractions allowed) or an HTTP date, never negative.
    public static func retryAfter(in response: HTTPURLResponse?) -> Duration? {
        guard let value = response?.value(forHTTPHeaderField: "retry-after")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = Double(value), seconds.isFinite { return .seconds(max(0, seconds)) }
        guard let date = try? Date(value, strategy: .http) else { return nil }
        return .seconds(max(0, date.timeIntervalSinceNow))
    }

    /// Providers answer an oversized prompt with 400 or 413 and say so only in words.
    public var overflowsContext: Bool {
        status == 413 || status == 400 && ["too long", "exceeds the maximum", "context window", "context length", "token count exceeds"].contains { message.localizedCaseInsensitiveContains($0) }
    }
    /// A provider with no credit left answers 402, or 400 with words about it, or 429 with the hard-credit code. Other 429s, whose words also mention quota or billing, are per-minute limits that clear.
    var outOfCredit: Bool {
        status == 402 || status == 400 && ["insufficient", "credit balance", "billing", "quota exceeded"].contains { message.localizedCaseInsensitiveContains($0) } || status == 429 && (code ?? message).contains("insufficient_quota")
    }
    /// A model id the provider does not serve is a 404, or a 400 that says so.
    var modelMissing: Bool {
        status == 404 || status == 400 && ["model_not_found", "does not exist"].contains { message.localizedCaseInsensitiveContains($0) }
    }
    public var errorDescription: String? { message.isEmpty ? "The model provider answered HTTP \(status)." : "The model provider answered HTTP \(status): \(message)" }
}

/// This Mac has no network path, so a request to a model over the internet fails at once instead of waiting out a timeout.
public struct NetworkOffline: Error, LocalizedError, Equatable {
    public init() {}
    public var errorDescription: String? { String(localized: "This Mac is offline.", bundle: .module, comment: "Error when a request needs the internet and there is no connection") }
}

public enum ErrorClass: Hashable, Sendable {
    case contextOverflow, rateLimited, auth, billing, modelNotFound, retryable, guardrail, toolBadArgs, toolPermanent, userDenied, cancelled, fatal
    /// No network path. Retrying cannot help until it returns, and nothing else is tried.
    case offline

    /// Why a retry happens, for the line the person sees.
    var retryReason: String {
        self == .rateLimited ? String(localized: "the model is rate limited", bundle: .module, comment: "Why a retry is happening, in the line 'Retrying in 5 s, attempt 1: <reason>.'")
            : String(localized: "the model did not answer", bundle: .module, comment: "Why a retry is happening, in the line 'Retrying in 5 s, attempt 1: <reason>.'")
    }
}

/// What the loop does about a failure. Only model rounds are ever retried: a tool call runs once, so no retry
/// can repeat an outward action.
public enum Recovery: Equatable, Sendable {
    case retry(after: Duration)
    case compact
    case stop
}

public enum ErrorClassifier {
    static let retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]
    static let rateLimitDelays: [Duration] = [.seconds(5), .seconds(15)]
    static let compactions = 3
    static let longestDelay = Duration.seconds(60)

    public static func classify(_ error: Error) -> ErrorClass {
        let cause = (error as? LanguageModelSession.ToolCallError)?.underlyingError ?? error
        switch cause {
        case is CancellationError: return .cancelled
        case is ModelStall: return .retryable
        case is NetworkOffline: return .offline
        case _ where cause.isRefusal: return .userDenied
        case let chat as ChatError:
            switch chat {
            case .invalidRequest: return .toolBadArgs
            case .declined: return .userDenied
            case .contextTooLarge, .contextExhaustedMidTask: return .contextOverflow
            case .toolFailed: return .toolPermanent
            case .modelDeclined: return .guardrail
            case .unavailable, .imagesUnavailable, .invalidImage: return .fatal
            }
        case let model as LanguageModelError:
            switch model {
            case .contextSizeExceeded: return .contextOverflow
            case .rateLimited: return .rateLimited
            case .timeout: return .retryable
            case .guardrailViolation, .refusal: return .guardrail
            default: return .fatal
            }
        case let pcc as PrivateCloudComputeLanguageModel.Error:
            switch pcc {
            case .networkFailure, .serviceUnavailable: return .retryable
            case .quotaLimitReached: return .fatal
            @unknown default: return .fatal
            }
        case let http as HTTPFailure:
            if http.overflowsContext { return .contextOverflow }
            if http.outOfCredit { return .billing }
            if http.modelMissing { return .modelNotFound }
            switch http.status {
            case 401, 403: return .auth
            case 429: return .rateLimited
            // Only a timeout and a server failure may succeed unchanged; a 409 or any other 4xx would fail the same way again.
            case 408, 500...599: return .retryable
            default: return .fatal
            }
        case let url as URLError:
            switch url.code {
            case .cancelled: return .cancelled
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return .offline
            case .timedOut, .networkConnectionLost, .secureConnectionFailed, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return .retryable
            default: return .fatal
            }
        default:
            return error is LanguageModelSession.ToolCallError ? .toolPermanent : .fatal
        }
    }

    /// `attempt` counts earlier recoveries of the same class in this turn, so each class has its own bound.
    /// `jitter` is the share added to a wait, so many clients do not come back together.
    public static func recovery(for error: Error, attempt: Int, jitter: Double = .random(in: 0...0.25)) -> Recovery {
        let hint = (error as? HTTPFailure)?.retryAfter
        switch classify(error) {
        case .retryable: return retry(retryDelays, attempt, hint, jitter)
        case .rateLimited: return retry(rateLimitDelays, attempt, hint, jitter)
        case .contextOverflow: return attempt < compactions ? .compact : .stop
        case .toolBadArgs, .toolPermanent, .userDenied, .auth, .billing, .modelNotFound, .guardrail, .cancelled, .fatal, .offline: return .stop
        }
    }

    private static func retry(_ delays: [Duration], _ attempt: Int, _ hint: Duration?, _ jitter: Double) -> Recovery {
        guard attempt < delays.count else { return .stop }
        return .retry(after: min(max(delays[attempt], hint ?? .zero) * (1 + jitter), longestDelay))
    }
}

/// What went wrong with the selected model, in terms a banner can act on.
public enum FailureKind: String, Hashable, Sendable {
    case noModelSelected, notReady, auth, billing, rateLimited, overloaded, offline, stalled, contextOverflow, modelNotFound, capabilityMissing, refused, badRequest, emptyReply, unknown
}

/// A button the banner offers. The UI picks its buttons from these and never reads the message.
public enum FailureAction: String, Hashable, Sendable { case retry, openSettings }

/// A model failure as the person reads it: one sentence that names the model, and what they can do next. Rick never answers with another model, so none of these says it did.
public struct ModelFailure: Error, LocalizedError, Equatable, Sendable {
    public var kind: FailureKind
    public var message: String
    public var actions: [FailureAction]
    public var retryAfter: Duration?
    public var errorDescription: String? { message }

    public init(_ kind: FailureKind, _ message: String, actions: [FailureAction], retryAfter: Duration? = nil) {
        self.kind = kind; self.message = message; self.actions = actions; self.retryAfter = retryAfter
    }

    public static let noModelSelected = ModelFailure(.noModelSelected, String(localized: "No model selected. Pick one to start.", bundle: .module, comment: "Chat error banner"), actions: [.openSettings])

    /// A missing key, consent, address or Apple setup. `reason` is the full sentence.
    public static func notReady(_ reason: String) -> ModelFailure { ModelFailure(.notReady, reason, actions: [.openSettings]) }

    /// The model cannot do what the request needs, such as read a picture or call a tool. `what` finishes "<model> cannot ...".
    public static func capabilityMissing(model: String, _ what: String) -> ModelFailure {
        ModelFailure(.capabilityMissing, String(localized: "\(model) cannot \(what).", bundle: .module, comment: "Chat error banner; the first argument names a model, the second finishes the sentence, such as: read images"), actions: [.openSettings])
    }

    /// The model finished a round with no text and no error, which is its own doing and is said so.
    public static func emptyReply(model: String) -> ModelFailure {
        ModelFailure(.emptyReply, String(localized: "\(model) returned an empty reply.", bundle: .module, comment: "Chat error banner; the argument names a model"), actions: [.retry])
    }

    /// The failure a banner reads for `message`, or nil when `message` did not come from one. The last few model failures are kept only so the UI can pair them with the text that reached it; a failure from another chat never displaces this one. O(`recentLimit`).
    public static func reported(matching message: String) -> ModelFailure? { recent.withLock { $0.last { $0.message == message } } }
    @discardableResult public func noted() -> Self { Self.recent.withLock { $0.append(self); if $0.count > Self.recentLimit { $0.removeFirst() } }; return self }
    private static let recentLimit = 16
    private static let recent = OSAllocatedUnfairLock<[ModelFailure]>(initialState: [])
}

extension ErrorClassifier {
    /// A failed model call as a typed failure. `model` is how the person knows the selected model, such as `claude-sonnet-5-5 (Anthropic)`.
    /// A call that was cancelled has no failure; it comes back as `unknown`, which no caller shows. O(1).
    public static func failure(for error: Error, model: String) -> ModelFailure {
        let cause = (error as? LanguageModelSession.ToolCallError)?.underlyingError ?? error
        let http = cause as? HTTPFailure
        let status = http.map { " (HTTP \($0.status))" } ?? ""
        let said = http.map { String($0.message.prefix(200)) }.flatMap { $0.isEmpty ? nil : $0 }
        switch classify(cause) {
        case .auth:
            return ModelFailure(.auth, String(localized: "\(model) rejected your API key\(status).", bundle: .module, comment: "Chat error banner; the first argument names a model, the second may be ' (HTTP 401)'"), actions: [.openSettings])
        case .billing:
            return ModelFailure(.billing, String(localized: "\(model) says the account is out of credit.", bundle: .module, comment: "Chat error banner; the argument names a model"), actions: [.openSettings, .retry])
        case .rateLimited:
            let wait = http?.retryAfter.map { max(1, Int($0.components.seconds)) }
            let message = wait.map { String(localized: "\(model) is rate limiting requests. Try again in about \($0) s.", bundle: .module, comment: "Chat error banner; the first argument names a model, the second is seconds") } ?? String(localized: "\(model) is rate limiting requests. Try again in a minute.", bundle: .module, comment: "Chat error banner; the argument names a model")
            return ModelFailure(.rateLimited, message, actions: [.retry], retryAfter: http?.retryAfter)
        case .modelNotFound:
            return ModelFailure(.modelNotFound, String(localized: "\(model) is not served by the provider. It may have been retired.", bundle: .module, comment: "Chat error banner; the argument names a model"), actions: [.openSettings])
        case .contextOverflow:
            return ModelFailure(.contextOverflow, String(localized: "This chat no longer fits \(model)’s window, even after compacting.", bundle: .module, comment: "Chat error banner; the argument names a model"), actions: [.retry])
        case .guardrail:
            return ModelFailure(.refused, String(localized: "\(model) declined this request.", bundle: .module, comment: "Chat error banner; the argument names a model"), actions: [])
        case .offline: return offline(model: model)
        case .retryable:
            if let url = cause as? URLError, url.code != .timedOut { return offline(model: model) }
            if cause is URLError || cause is ModelStall { return stalled(model: model) }
            if case .timeout? = cause as? LanguageModelError { return stalled(model: model) }
            return ModelFailure(.overloaded, String(localized: "\(model) is having trouble\(status). Your message is saved.", bundle: .module, comment: "Chat error banner; the first argument names a model, the second may be ' (HTTP 503)'"), actions: [.retry])
        case .fatal where http.map({ (400..<500).contains($0.status) }) == true:
            if let http, ["tool", "function", "image", "vision", "multimodal"].contains(where: { http.message.localizedCaseInsensitiveContains($0) }) {
                return ModelFailure(.capabilityMissing, String(localized: "\(model) rejected what Rick sent. It may not support tools or images.", bundle: .module, comment: "Chat error banner; the argument names a model"), actions: [.openSettings])
            }
            return ModelFailure(.badRequest, String(localized: "\(model) rejected the request\(said.map { ": " + $0 } ?? "").", bundle: .module, comment: "Chat error banner; the first argument names a model, the second may be ': <provider text>'"), actions: [.retry])
        case .fatal, .cancelled, .toolBadArgs, .toolPermanent, .userDenied:
            return ModelFailure(.unknown, String(localized: "\(model) returned an error\(said.map { ": " + $0 } ?? "").", bundle: .module, comment: "Chat error banner; the first argument names a model, the second may be ': <provider text>'"), actions: [.retry])
        }
    }

    public static func offline(model: String) -> ModelFailure {
        ModelFailure(.offline, String(localized: "No internet. Rick is set to \(model), which needs it. Rick won’t switch models.", bundle: .module, comment: "Chat error banner; the argument names a model"), actions: [.retry])
    }

    public static func stalled(model: String) -> ModelFailure {
        ModelFailure(.stalled, String(localized: "\(model) stopped responding.", bundle: .module, comment: "Chat error banner; the argument names a model"), actions: [.retry])
    }
}
