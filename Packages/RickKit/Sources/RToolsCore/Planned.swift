import Foundation
import RChat

/// What a call decided while it was being asked about. The change that is shown on the card is the one applied, so nothing is worked out a second time after the person agreed.
package final class Planned<Value>: @unchecked Sendable {
    private var made: Value?

    package init() {}

    package func keep(_ value: Value) -> Value { made = value; return value }

    package func take() throws -> Value {
        guard let made else { throw ChatError.invalidRequest("Nothing was planned, so nothing was changed.") }
        return made
    }
}
