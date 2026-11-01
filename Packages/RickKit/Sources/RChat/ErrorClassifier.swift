import Foundation
import FoundationModels

/// A failed provider call, for backends that speak HTTP. The router phase throws this for cloud models.
public struct HTTPFailure: Error, Equatable {
    public var status: Int
    public var retryAfter: Duration?
    public init(status: Int, retryAfter: Duration? = nil) { self.status = status; self.retryAfter = retryAfter }
}

public enum ErrorClass: Hashable, Sendable {
    case contextOverflow, rateLimited, auth, retryable, guardrail, toolBadArgs, toolPermanent, userDenied, cancelled, fatal

    /// Why a retry happens, for the line the person sees.
    var retryReason: String { self == .rateLimited ? "the model is rate limited" : "the model did not answer" }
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
            case .unavailable, .systemFailure, .imagesUnavailable, .invalidImage: return .fatal
            }
        case let model as LanguageModelError:
            switch model {
            case .contextSizeExceeded: return .contextOverflow
            case .rateLimited: return .rateLimited
            case .timeout: return .retryable
            case .guardrailViolation, .refusal: return .guardrail
            default: return .fatal
            }
        case let http as HTTPFailure:
            switch http.status {
            case 401, 403: return .auth
            case 413: return .contextOverflow
            case 429: return .rateLimited
            case 408, 409, 500...599: return .retryable
            default: return .fatal
            }
        case let url as URLError:
            switch url.code {
            case .cancelled: return .cancelled
            case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return .retryable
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
