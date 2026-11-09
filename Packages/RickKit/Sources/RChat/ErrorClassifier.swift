import Foundation
import FoundationModels

/// A failed provider call, for backends that speak HTTP. `message` is the provider's own words with any credential already removed.
public struct HTTPFailure: Error, LocalizedError, Equatable {
    public var status: Int
    public var retryAfter: Duration?
    public var message: String
    public init(status: Int, retryAfter: Duration? = nil, message: String = "") { self.status = status; self.retryAfter = retryAfter; self.message = message }

    /// Providers answer an oversized prompt with 400 or 413 and say so only in words.
    public var overflowsContext: Bool {
        status == 413 || status == 400 && ["too long", "exceeds the maximum", "context window", "context length", "token count exceeds"].contains { message.localizedCaseInsensitiveContains($0) }
    }
    public var errorDescription: String? { message.isEmpty ? "The model provider answered HTTP \(status)." : "The model provider answered HTTP \(status): \(message)" }
}

public enum ErrorClass: Hashable, Sendable {
    case contextOverflow, rateLimited, auth, retryable, guardrail, toolBadArgs, toolPermanent, userDenied, cancelled, fatal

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
        case .auth, .guardrail, .cancelled, .fatal: return .stop
        }
    }

    private static func retry(_ delays: [Duration], _ attempt: Int, _ hint: Duration?) -> Recovery {
        guard attempt < delays.count else { return .stop }
        return .retry(after: min(max(delays[attempt], hint ?? .zero), longestDelay))
    }
}
