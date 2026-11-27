import AVFoundation
import CoreAudio
import Foundation
import RHome

enum SystemAudioError: Error, LocalizedError {
    /// Core Audio refused the tap or its device. Without a status API, a missing System Audio Recording grant is the usual cause.
    case refused(OSStatus)

    var errorDescription: String? {
        switch self {
        case .refused(let status): "macOS refused system audio capture (status \(status)). Allow Rick under System Settings > Privacy & Security > Screen & System Audio Recording."
        }
    }
}

/// Records what the call app plays: a Core Audio process tap on the app's audio processes (helpers included), read through a private aggregate device and written to `them.m4a`.
/// With no process of the app found it taps every app but Rick instead (`scope`), and the meeting says so. Rick's own audio is never in either tap.
/// The aggregate device follows the default output, so it is rebuilt when AirPods or another output take over; the file just continues.
final class SystemAudioRecorder: @unchecked Sendable {
    enum Scope { case app, everything }

    let scope: Scope
    private let writer: ChannelWriter
    private let format: AVAudioFormat
    private let tapID: AudioObjectID
    private let tapUUID: UUID
    private let queue = DispatchQueue(label: "com.katipally.rick.meetings.tap", qos: .userInitiated)

    // Confined to `queue` once running.
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var outputListener: AudioPropertyListener?

    var lastSound: Date { writer.lastSound }
    var heardSound: Bool { writer.heardSound }

    /// Creates the tap and starts reading it. Blocks on Core Audio (the first call may wait on the permission prompt), so it runs on a dispatch thread.
    static func start(bundleID: String?, folder: URL, origin: Double, opened: @escaping @Sendable (MeetingAudioFile) -> Void) async throws -> SystemAudioRecorder {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    let recorder = try SystemAudioRecorder(bundleID: bundleID, folder: folder, origin: origin, opened: opened)
                    do { try recorder.startAggregate() } catch {
                        recorder.teardown()
                        throw error
                    }
                    return recorder
                })
            }
        }
    }

    private init(bundleID: String?, folder: URL, origin: Double, opened: @escaping @Sendable (MeetingAudioFile) -> Void) throws {
        let processes = bundleID.map { id in AudioProcesses.snapshot(inputOnly: false).filter { AudioProcesses.belongs($0.bundleID, to: id) }.map(\.objectID) } ?? []
        let description: CATapDescription
        if processes.isEmpty {
            description = CATapDescription(monoGlobalTapButExcludeProcesses: AudioProcesses.ownObject().map { [$0] } ?? [])
            scope = .everything
        } else {
            description = CATapDescription(monoMixdownOfProcesses: processes)
            description.isProcessRestoreEnabled = true
            scope = .app
        }
        description.name = "Rick meeting audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else { throw SystemAudioError.refused(status) }
        guard var stream = CoreAudioObject.value(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription()), let format = AVAudioFormat(streamDescription: &stream) else {
            AudioHardwareDestroyProcessTap(tap)
            throw SystemAudioError.refused(kAudioHardwareUnspecifiedError)
        }
        tapID = tap
        tapUUID = description.uuid
        self.format = format
        writer = ChannelWriter(channel: .them, folder: folder, origin: origin, device: { nil }, opened: opened)
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                outputListener?.cancel()
                teardown()
                continuation.resume()
            }
        }
        await writer.finish()
    }

    /// Builds the aggregate device around the tap and starts its IO. The default output is its clock, which the tapped app is playing to.
    private func startAggregate() throws {
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Rick meeting audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUUID.uuidString, kAudioSubTapDriftCompensationKey: true]]
        ]
        if let output = CoreAudioObject.defaultOutputUID() {
            description[kAudioAggregateDeviceMainSubDeviceKey] = output
            description[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: output]]
        }
        var device = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
        guard status == noErr else { throw SystemAudioError.refused(status) }
        aggregate = device
        let writer = writer, format = format
        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, inputTime, _, _ in
            guard let copy = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil)?.copied() else { return }
            let stamp = inputTime.pointee
            writer.append(copy, hostSeconds: stamp.mFlags.contains(.hostTimeValid) ? AVAudioTime.seconds(forHostTime: stamp.mHostTime) : HostClock.now())
        }
        guard status == noErr, let proc else { throw SystemAudioError.refused(status) }
        ioProc = proc
        status = AudioDeviceStart(device, proc)
        guard status == noErr else { throw SystemAudioError.refused(status) }
        if outputListener == nil {
            outputListener = AudioPropertyListener(object: CoreAudioObject.system, selector: kAudioHardwarePropertyDefaultOutputDevice, queue: queue) { [weak self] in self?.rebuild() }
        }
    }

    private func rebuild() {
        stopAggregate()
        do { try startAggregate() } catch { RickLog.error("Meeting system audio did not follow the output device: \(error.localizedDescription)") }
    }

    private func stopAggregate() {
        if let ioProc {
            AudioDeviceStop(aggregate, ioProc)
            AudioDeviceDestroyIOProcID(aggregate, ioProc)
        }
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        ioProc = nil
        aggregate = AudioObjectID(kAudioObjectUnknown)
    }

    private func teardown() {
        stopAggregate()
        AudioHardwareDestroyProcessTap(tapID)
    }
}
