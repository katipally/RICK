import AVFoundation
import CoreAudio
import Foundation
import Synchronization

/// Thin typed reads of Core Audio properties. Every read answers nil when the object is gone or refuses, because processes and devices come and go.
enum CoreAudioObject {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func value<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T) -> T? {
        var address = address(selector, scope: scope), size = UInt32(MemoryLayout<T>.size), value = initial
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func array<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, of _: T.Type) -> [T] {
        var address = address(selector), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        return [T](unsafeUninitializedCapacity: count) { buffer, initialized in
            var bytes = UInt32(count * MemoryLayout<T>.stride)
            let status = AudioObjectGetPropertyData(object, &address, 0, nil, &bytes, buffer.baseAddress!)
            initialized = status == noErr ? Int(bytes) / MemoryLayout<T>.stride : 0
        }
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector), size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size), value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func defaultDevice(input: Bool) -> AudioObjectID? {
        let id = value(system, input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(kAudioObjectUnknown))
        return id == kAudioObjectUnknown ? nil : id
    }

    static func defaultInputName() -> String? { defaultDevice(input: true).flatMap { string($0, kAudioObjectPropertyName) } }
    static func defaultOutputUID() -> String? { defaultDevice(input: false).flatMap { string($0, kAudioDevicePropertyDeviceUID) } }
}

/// One process that has registered with Core Audio.
struct AudioProcess: Sendable, Equatable {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String
    let isRunningInput: Bool
    let isRunningOutput: Bool
}

enum AudioProcesses {
    /// The processes Core Audio knows, without Rick's own. `inputOnly` keeps those capturing now and skips reading the rest.
    /// O(P) property reads for P processes, a few milliseconds.
    static func snapshot(inputOnly: Bool, excluding own: pid_t = getpid()) -> [AudioProcess] {
        CoreAudioObject.array(CoreAudioObject.system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self).compactMap { object in
            let input = CoreAudioObject.value(object, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)) ?? 0
            if inputOnly, input == 0 { return nil }
            guard let pid = CoreAudioObject.value(object, kAudioProcessPropertyPID, initial: pid_t(0)), pid != own else { return nil }
            let output = CoreAudioObject.value(object, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) ?? 0
            return AudioProcess(objectID: object, pid: pid, bundleID: CoreAudioObject.string(object, kAudioProcessPropertyBundleID) ?? "", isRunningInput: input != 0, isRunningOutput: output != 0)
        }
    }

    /// Rick's own process object, nil while Rick has no audio open.
    static func ownObject() -> AudioObjectID? {
        var address = CoreAudioObject.address(kAudioHardwarePropertyTranslatePIDToProcessObject), pid = getpid(), object = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(CoreAudioObject.system, &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    /// Whether `bundleID` is `app` or one of its helper processes (`com.google.Chrome.helper`).
    static func belongs(_ bundleID: String, to app: String) -> Bool { bundleID == app || bundleID.hasPrefix(app + ".") }
}

/// A property listener that removes itself when released. The handler runs on `queue`; it only ever wakes work up, since listeners may not fire for every change.
final class AudioPropertyListener: @unchecked Sendable {
    private let object: AudioObjectID
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock
    private let selector: AudioObjectPropertySelector
    private let active = Mutex(true)

    init(object: AudioObjectID, selector: AudioObjectPropertySelector, queue: DispatchQueue, handler: @escaping @Sendable () -> Void) {
        self.object = object
        self.selector = selector
        self.queue = queue
        block = { _, _ in handler() }
        var address = CoreAudioObject.address(selector)
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) != noErr { active.withLock { $0 = false } }
    }

    func cancel() {
        guard active.withLock({ let was = $0; $0 = false; return was }) else { return }
        var address = CoreAudioObject.address(selector)
        AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
    }

    deinit { cancel() }
}

/// Seconds on the clock audio timestamps use, so two channels recorded apart line up.
enum HostClock {
    static func now() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }
    static func seconds(of time: AVAudioTime?) -> Double { time?.isHostTimeValid == true ? AVAudioTime.seconds(forHostTime: time!.hostTime) : now() }
}
