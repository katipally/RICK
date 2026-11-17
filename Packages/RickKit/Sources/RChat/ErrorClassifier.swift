import Foundation
import FoundationModels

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

public enum ErrorClass: Hashable, Sendable {
    case contextOverflow, rateLimited, auth, billing, modelNotFound, retryable, guardrail, toolBadArgs, toolPermanent, userDenied, cancelled, fatal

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
    case reportToModel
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
            case 408, 409, 500...599: return .retryable
            default: return .fatal
            }
        case let url as URLError:
            switch url.code {
            case .cancelled: return .cancelled
            case .timedOut, .networkConnectionLost, .secureConnectionFailed, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return .retryable
            default: return .fatal
            }
        default:
            return error is LanguageModelSession.ToolCallError ? .toolPermanent : .fatal
        }
    }

    /// `attempt` counts earlier recoveries of the same class in this turn, so each class has its own bound.
    public static func recovery(for error: Error, attempt: Int) -> Recovery {
        let hint = (error as? HTTPFailure)?.retryAfter
        switch classify(error) {
        case .retryable: return retry(retryDelays, attempt, hint)
        case .rateLimited: return retry(rateLimitDelays, attempt, hint)
        case .contextOverflow: return attempt < compactions ? .compact : .stop
        case .toolBadArgs, .toolPermanent, .userDenied: return .reportToModel
        case .auth, .billing, .modelNotFound, .guardrail, .cancelled, .fatal: return .stop
        }
    }

    private static func retry(_ delays: [Duration], _ attempt: Int, _ hint: Duration?) -> Recovery {
        guard attempt < delays.count else { return .stop }
        return .retry(after: min(max(delays[attempt], hint ?? .zero), longestDelay))
    }
}
