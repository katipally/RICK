@preconcurrency import AVFoundation
import os

/// Carries microphone buffers off the audio thread, in order, so format conversion and analysis never run on it.
/// The audio thread copies each buffer into one of `capacity` slots allocated up front and hands its index to a task, so it never allocates or does the work itself.
/// When the task falls behind and every slot is taken, the newest audio is dropped, never reordered. Slots are reused, so nothing is kept once processed.
final class AudioRelay: @unchecked Sendable {
    /// Calls in flight before audio is dropped: about 1.6 seconds at the tap's usual 100 ms per call. Not measured.
    static let capacity = 16
    /// The audio one slot holds. A longer tap buffer takes several slots.
    private static let slotSeconds = 0.125

    private final class Slot {
        let buffer: AVAudioPCMBuffer
        var time: AVAudioTime?
        var offset: AVAudioFramePosition = 0
        init(buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    }

    private let slots: [Slot]
    private let process: InputHandler
    private let taken = OSAllocatedUnfairLock(initialState: 0)
    private let ready: AsyncStream<Int>.Continuation
    /// The audio thread's next slot. Only `push` touches it, and the tap calls it one buffer at a time.
    private var next = 0
    private var worker: Task<Void, Never>?

    /// Nil when the slots cannot be allocated for `format`. `process` runs on the relay's task, one buffer at a time, with a slot it must copy from to keep.
    init?(format: AVAudioFormat, priority: TaskPriority, process: @escaping InputHandler) {
        let frames = AVAudioFrameCount((format.sampleRate * Self.slotSeconds).rounded(.up))
        var slots: [Slot] = []
        for _ in 0..<Self.capacity {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
            slots.append(Slot(buffer: buffer))
        }
        self.slots = slots
        self.process = process
        let (indices, ready) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingOldest(Self.capacity))
        self.ready = ready
        worker = Task(priority: priority) { [self] in
            for await index in indices { deliver(self.slots[index]) }
        }
    }

    /// The audio thread's handler: copies `buffer` channel 0 into free slots, dropping what does not fit.
    func push(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        guard let source = buffer.floatChannelData?[0] else { return }
        var offset: AVAudioFrameCount = 0
        while offset < buffer.frameLength {
            guard taken.withLock({ guard $0 < Self.capacity else { return false }; $0 += 1; return true }) else { return }
            let slot = slots[next]
            let frames = min(buffer.frameLength - offset, slot.buffer.frameCapacity)
            slot.buffer.floatChannelData?[0].update(from: source + Int(offset), count: Int(frames))
            slot.buffer.frameLength = frames
            (slot.time, slot.offset) = (time, AVAudioFramePosition(offset))
            ready.yield(next)
            next = (next + 1) % Self.capacity
            offset += frames
        }
    }

    /// Takes no more audio and returns once what was taken has been processed. Safe to call more than once, from any thread.
    func close() async {
        ready.finish()
        await worker?.value
    }

    private func deliver(_ slot: Slot) {
        if let base = slot.time {
            // A tap buffer split over slots carries its time on the first; the rest are placed after it, here and not on the audio thread.
            let time = slot.offset == 0 || !base.isSampleTimeValid ? base : AVAudioTime(sampleTime: base.sampleTime + slot.offset, atRate: base.sampleRate)
            process(slot.buffer, time)
        }
        slot.time = nil
        taken.withLock { $0 -= 1 }
    }
}
