import Foundation

/// Newest-wins backpressure for one phone's video: one frame in flight, one pending. A dropped delta frame breaks every later one until the next keyframe, so after
/// one the slot refuses deltas until a keyframe arrives and reports the moment it entered that state once, for the encoder to force an IDR. O(1) per call.
struct MediaSlot: Sendable {
    struct Outcome: Equatable {
        /// Put this on the wire now.
        var send: MediaFrame?
        /// The slot just started needing a keyframe.
        var needsKeyframe = false
    }

    private(set) var pending: MediaFrame?
    private(set) var inFlight = false
    private(set) var needsKeyframe = false
    private(set) var drops = 0

    mutating func offer(_ frame: MediaFrame) -> Outcome {
        if needsKeyframe {
            guard frame.keyframe else {
                drops += 1
                return Outcome()
            }
            needsKeyframe = false
        }
        guard inFlight else {
            inFlight = true
            return Outcome(send: frame)
        }
        guard let old = pending else {
            pending = frame
            return Outcome()
        }
        if frame.keyframe {
            drops += 1
            pending = frame
            return Outcome()
        }
        // A delta frame is lost either way: the new one if a keyframe is waiting (it is kept), else both, since the new one would refer to the old.
        needsKeyframe = true
        if old.keyframe { drops += 1 } else { drops += 2; pending = nil }
        return Outcome(needsKeyframe: true)
    }

    /// The frame in flight left. Returns the pending one, now in flight.
    mutating func sent() -> MediaFrame? {
        let next = pending.take()
        inFlight = next != nil
        return next
    }

    /// A frame that can never go out, so every delta after it would refer to nothing: counted as dropped, and the next frame to go out must be a keyframe.
    mutating func reject() {
        drops += 1
        needsKeyframe = true
    }

    /// No link to send on: whatever was held is gone, and the next frame to go out must be a keyframe.
    mutating func disconnect() {
        pending = nil
        inFlight = false
        needsKeyframe = true
    }
}
