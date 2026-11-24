import AVFoundation
import Foundation

/// Decodes the Opus audio in an Ogg file, which is what a Telegram voice note is. AudioToolbox has no Ogg file type, so the pages are read here and each packet goes to the system's Opus decoder.
public enum OggOpus {
    public enum Failure: LocalizedError {
        case notOpus, truncated, tooLong, decoder(String)

        public var errorDescription: String? {
            switch self {
            case .notOpus: "This is not Ogg Opus audio."
            case .truncated: "The audio file is cut off."
            case .tooLong: "The audio is too long."
            case .decoder(let reason): "The audio could not be decoded: \(reason)"
            }
        }
    }

    public static let sampleRate = 48_000.0
    /// Ten minutes, so a file at the 20 MB download limit cannot decode into gigabytes of samples.
    public static let maxFrames = 600 * 48_000

    /// The packets of the first logical stream in page order. A packet can span pages: a lacing value of 255 means it goes on in the next segment, and any smaller value ends it. O(bytes).
    static func packets(in bytes: [UInt8]) throws -> [[UInt8]] {
        var packets: [[UInt8]] = []
        var pending: [UInt8] = []
        var stream: ArraySlice<UInt8>?
        var at = 0
        while at + 27 <= bytes.count {
            guard bytes[at..<at + 4].elementsEqual("OggS".utf8) else { throw Failure.notOpus }
            let lacing = at + 27
            let body = lacing + Int(bytes[at + 26])
            guard body <= bytes.count else { throw Failure.truncated }
            let end = body + bytes[lacing..<body].reduce(0) { $0 + Int($1) }
            guard end <= bytes.count else { throw Failure.truncated }
            defer { at = end }
            let serial = bytes[at + 14..<at + 18]
            if stream == nil { stream = serial }
            guard serial.elementsEqual(stream!) else { continue }
            var cursor = body
            for value in bytes[lacing..<body] {
                pending += bytes[cursor..<cursor + Int(value)]
                cursor += Int(value)
                if value < 255 { packets.append(pending); pending = [] }
            }
        }
        return packets
    }

    /// Samples per packet from its table-of-contents byte (RFC 6716 section 3.1) at 48 kHz, or nil for a packet too short to say.
    static func frames(in packet: [UInt8]) -> Int? {
        guard let toc = packet.first else { return nil }
        let config = Int(toc >> 3)
        let each = config < 12 ? [480, 960, 1920, 2880][config % 4] : config < 16 ? [480, 960][config % 2] : [120, 240, 480, 960][config % 4]
        switch toc & 3 {
        case 0: return each
        case 1, 2: return 2 * each
        default: return packet.count > 1 ? Int(packet[1] & 0x3F) * each : nil
        }
    }

    /// Hands each decoded 48 kHz float buffer to `sink` in order, so the whole file is never held as samples. Returns the frames decoded, which is 0 for a file with no audio.
    @discardableResult
    public static func decode(_ data: Data, into sink: (AVAudioPCMBuffer) throws -> Void) throws -> Int {
        let packets = try packets(in: [UInt8](data))
        guard packets.count >= 2, packets[0].count >= 19, packets[0].starts(with: "OpusHead".utf8), packets[0][18] == 0, (1...2).contains(packets[0][9]) else { throw Failure.notOpus }
        let audio = packets.dropFirst(2).filter { !$0.isEmpty }
        guard let first = audio.first, let perPacket = frames(in: first) else { return 0 }
        let channels = AVAudioChannelCount(packets[0][9])
        var description = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(perPacket),
                                                      mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        guard let compressed = AVAudioFormat(streamDescription: &description), let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: false),
              let converter = AVAudioConverter(from: compressed, to: pcm), let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(perPacket)) else { throw Failure.decoder("no Opus decoder") }
        let input = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: audio.map(\.count).max() ?? 0)
        guard let descriptions = input.packetDescriptions else { throw Failure.decoder("no packet table") }
        var total = 0
        for packet in audio {
            guard frames(in: packet) == perPacket else { throw Failure.decoder("the packet sizes vary") }
            total += perPacket
            guard total <= maxFrames else { throw Failure.tooLong }
            packet.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
            input.byteLength = UInt32(packet.count)
            input.packetCount = 1
            descriptions[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
            var fed = false
            var failure: NSError?
            let status = converter.convert(to: output, error: &failure) { _, state in
                if fed { state.pointee = .noDataNow; return nil }
                fed = true
                state.pointee = .haveData
                return input
            }
            if status == .error { throw Failure.decoder(failure?.localizedDescription ?? "unknown error") }
            if output.frameLength > 0 { try sink(output) }
        }
        return total
    }
}
