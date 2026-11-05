import Foundation
import RChat

/// Which task is using which app. Two tasks driving one app would click over each other, so the second is refused until the first ends.
/// An owner that is gone counts as released, so a turn that never reached its cleanup cannot hold an app forever.
@MainActor
final class AppClaims {
    static let shared = AppClaims()

    private struct Claim { weak var owner: AnyObject? }
    private var claims: [String: Claim] = [:]

    func claim(_ bundleID: String, app: String, by owner: AnyObject) throws {
        if let holder = claims[bundleID]?.owner, holder !== owner { throw SoftFailure("\(app) is being used by another task. Choose another app or wait.") }
        claims[bundleID] = Claim(owner: owner)
    }

    func release(by owner: AnyObject) {
        claims = claims.filter { $0.value.owner != nil && $0.value.owner !== owner }
    }
}
