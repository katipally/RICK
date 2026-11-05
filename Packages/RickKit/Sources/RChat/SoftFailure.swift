import Foundation

package struct SoftFailure: LocalizedError, Sendable {
    let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}
