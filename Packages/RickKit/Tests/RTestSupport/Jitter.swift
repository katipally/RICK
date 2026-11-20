/// True when each delay is its base wait plus the 0 to 25% jitter a retry adds, so a test asserts a range instead of one value.
public func isJittered(_ delays: [Duration], from bases: [Duration]) -> Bool {
    delays.count == bases.count && zip(delays, bases).allSatisfy { $1 <= $0 && $0 <= $1 * 1.25 }
}
