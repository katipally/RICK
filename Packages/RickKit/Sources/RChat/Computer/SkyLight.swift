import CoreGraphics
import Darwin
import Foundation
import ObjectiveC
import os

/// How an event reached its process.
enum EventRoute: Sendable, Equatable {
    case skyLight
    case publicAPI
}

/// Private WindowServer entry points, each resolved once by name. Any of them can be missing on a given system, so every user has a fallback
/// or a refusal. The pointers are C function addresses that capture nothing, which is why sharing them across threads is safe.
struct SkyLightSymbols: @unchecked Sendable {
    typealias PostToPid = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Void
    typealias SetAuthenticationMessage = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Void
    typealias SetWindowLocation = @convention(c) (UnsafeMutableRawPointer, CGPoint) -> Void
    typealias SetIntegerField = @convention(c) (UnsafeMutableRawPointer, UInt32, Int64) -> Void
    typealias GetIntegerField = @convention(c) (UnsafeMutableRawPointer, UInt32) -> Int64
    typealias MainConnection = @convention(c) () -> UInt32
    typealias WindowOwner = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
    typealias ConnectionPSN = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32
    typealias ProcessForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    typealias PostEventRecord = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
    typealias FrontProcess = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias StealKeyFocus = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    typealias ReleaseKeyFocus = @convention(c) (Int32) -> Int32
    typealias KeyFocusProcess = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
    typealias ProcessPID = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<pid_t>) -> Int32
    typealias MessageFactory = @convention(c) (AnyClass, Selector, UnsafeMutableRawPointer, Int32, UInt32) -> UnsafeMutableRawPointer?
    typealias TapCallback = @convention(c) (UnsafeMutableRawPointer?, UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    typealias CreateTapForPid = @convention(c) (pid_t, UInt32, UInt32, UInt64, TapCallback, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?

    static let system = SkyLightSymbols()

    /// Deliver an event to one process through the activity-monitor path, which Chromium and Catalyst targets need before they treat it as live input.
    let postToPid: PostToPid?
    /// WindowServer gates synthetic keys for Chromium-class targets on this envelope from macOS 14.
    let setAuthenticationMessage: SetAuthenticationMessage?
    /// Stamps the point WindowServer hit-tests for a window-addressed event.
    let setWindowLocation: SetWindowLocation?
    /// Reaches event fields the public enum does not name (window routing, gesture ids).
    let setIntegerField: SetIntegerField?
    let getIntegerField: GetIntegerField?
    let mainConnection: MainConnection?
    let windowOwner: WindowOwner?
    let connectionPSN: ConnectionPSN?
    let processForPID: ProcessForPID?
    /// Delivers a key-window record to one process without activating it or raising a window.
    let postEventRecord: PostEventRecord?
    let frontProcess: FrontProcess?
    let stealKeyFocus: StealKeyFocus?
    let releaseKeyFocus: ReleaseKeyFocus?
    let keyFocusProcess: KeyFocusProcess?
    let processPID: ProcessPID?
    let messageFactory: MessageFactory?
    let createTapForPid: CreateTapForPid?

    private static let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    static let authenticationClass = "SLSEventAuthenticationMessage"
    static let authenticationSelector = "messageWithEventRecord:pid:version:"

    private init() {
        let handles = [dlopen(Self.path, RTLD_LAZY | RTLD_GLOBAL), dlopen(nil, RTLD_NOW)].compactMap { $0 }
        postToPid = Self.resolve(["SLEventPostToPid"], in: handles)
        setAuthenticationMessage = Self.resolve(["SLEventSetAuthenticationMessage"], in: handles)
        setWindowLocation = Self.resolve(["CGEventSetWindowLocation"], in: handles)
        setIntegerField = Self.resolve(["SLEventSetIntegerValueField"], in: handles)
        getIntegerField = Self.resolve(["CGEventGetIntegerValueField"], in: handles)
        mainConnection = Self.resolve(["CGSMainConnectionID"], in: handles)
        windowOwner = Self.resolve(["SLSGetWindowOwner"], in: handles)
        connectionPSN = Self.resolve(["SLSGetConnectionPSN"], in: handles)
        processForPID = Self.resolve(["GetProcessForPID"], in: handles)
        postEventRecord = Self.resolve(["SLPSPostEventRecordTo"], in: handles)
        frontProcess = Self.resolve(["_SLPSGetFrontProcess"], in: handles)
        stealKeyFocus = Self.resolve(["SLPSStealKeyFocusReturningID"], in: handles)
        releaseKeyFocus = Self.resolve(["SLPSReleaseKeyFocusWithID"], in: handles)
        keyFocusProcess = Self.resolve(["SLPSGetKeyFocusProcess"], in: handles)
        processPID = Self.resolve(["GetProcessPID"], in: handles)
        messageFactory = Self.resolve(["objc_msgSend"], in: handles)
        createTapForPid = Self.resolve(["CGEventTapCreateForPid"], in: handles)
    }

    private static func resolve<T>(_ names: [String], in handles: [UnsafeMutableRawPointer]) -> T? {
        for name in names {
            for handle in handles {
                if let address = dlsym(handle, name) { return unsafeBitCast(address, to: T.self) }
            }
        }
        return nil
    }

    var canPostToPid: Bool { postToPid != nil }

    var canPrimeKeyWindow: Bool {
        postEventRecord != nil && ((mainConnection != nil && windowOwner != nil && connectionPSN != nil) || processForPID != nil)
    }

    var canGuardKeyFocus: Bool {
        stealKeyFocus != nil && releaseKeyFocus != nil && mainConnection != nil && keyFocusProcess != nil && processPID != nil && createTapForPid != nil
    }

    // MARK: Events

    /// Posts to `pid` alone, through SkyLight when it resolved and through the public per-pid call otherwise. Neither route reaches any other process.
    /// `authenticated` is for keys only: mouse events with the envelope take a direct Mach path that skips the tap Chromium's window handler listens on.
    func post(_ event: CGEvent, to pid: pid_t, authenticated: Bool) -> EventRoute {
        guard let postToPid else {
            event.postToPid(pid)
            return .publicAPI
        }
        let raw = Self.address(of: event)
        if authenticated { attachAuthentication(to: raw, pid: pid) }
        postToPid(pid, raw)
        return .skyLight
    }

    /// `fields` use the raw SkyLight indices; without the SPI the public setter takes the same numbers.
    func stamp(_ event: CGEvent, fields: [(field: UInt32, value: Int64)], windowLocation: CGPoint?) {
        let raw = Self.address(of: event)
        for (field, value) in fields {
            if let setIntegerField { setIntegerField(raw, field, value) }
            else if let known = CGEventField(rawValue: field) { event.setIntegerValueField(known, value: value) }
        }
        if let windowLocation, let setWindowLocation { setWindowLocation(raw, windowLocation) }
    }

    private static func address(of event: CGEvent) -> UnsafeMutableRawPointer { Unmanaged.passUnretained(event).toOpaque() }

    /// macOS 14 has the class without the factory selector, and calling an unknown selector raises, so the class is asked first.
    private func attachAuthentication(to event: UnsafeMutableRawPointer, pid: pid_t) {
        guard let messageFactory, let setAuthenticationMessage,
              let envelope = NSClassFromString(Self.authenticationClass), let metaclass = object_getClass(envelope) else { return }
        let selector = NSSelectorFromString(Self.authenticationSelector)
        guard class_respondsToSelector(metaclass, selector), let record = Self.eventRecord(of: event) else { return }
        if let message = messageFactory(envelope, selector, record, pid, 0) { setAuthenticationMessage(event, message) }
    }

    /// The SLSEventRecord pointer inside a CGEvent. Its slot moved between releases, so the known offsets are tried in turn.
    private static func eventRecord(of event: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
        [24, 32, 16].lazy.compactMap { offset in UnsafeRawPointer(event).loadUnaligned(fromByteOffset: offset, as: UnsafeMutableRawPointer?.self) }.first
    }

    func integerField(_ event: UnsafeMutableRawPointer, _ field: UInt32) -> Int64? { getIntegerField?(event, field) }

    // MARK: Key-window records

    /// The 8-byte process serial number that owns `window`; the process's own when WindowServer cannot say.
    func serialNumber(window: UInt32, pid: pid_t) -> [UInt8]? {
        var psn = [UInt8](repeating: 0, count: Self.serialNumberSize)
        if let mainConnection, let windowOwner, let connectionPSN {
            var owner: UInt32 = 0
            if windowOwner(mainConnection(), window, &owner) == 0, owner != 0,
               psn.withUnsafeMutableBytes({ connectionPSN(owner, $0.baseAddress!) }) == 0 { return psn }
        }
        guard let processForPID, psn.withUnsafeMutableBytes({ processForPID(pid, $0.baseAddress!) }) == 0 else { return nil }
        return psn
    }

    static let serialNumberSize = 8

    /// The OSStatus of the post, or nil when the SPI is missing.
    func post(record: [UInt8], to psn: [UInt8]) -> Int32? {
        guard let postEventRecord else { return nil }
        let status = psn.withUnsafeBytes { target in record.withUnsafeBufferPointer { postEventRecord(target.baseAddress!, $0.baseAddress!) } }
        if status == WindowServerHealth.invalidConnection { WindowServerHealth.markInvalid() }
        return status
    }

    func pid(ofSerialNumber psn: [UInt8]) -> pid_t? {
        guard let processPID, psn != [UInt8](repeating: 0, count: Self.serialNumberSize) else { return nil }
        var pid: pid_t = 0
        return psn.withUnsafeBytes { processPID($0.baseAddress!, &pid) } == 0 && pid > 0 ? pid : nil
    }

    /// The process WindowServer has in front now, read directly because `NSWorkspace` only learns of a change on its next run-loop turn.
    func frontProcessPID() -> pid_t? {
        guard let frontProcess else { return nil }
        var psn = [UInt8](repeating: 0, count: Self.serialNumberSize)
        guard psn.withUnsafeMutableBytes({ frontProcess($0.baseAddress!) }) == 0 else { return nil }
        return pid(ofSerialNumber: psn)
    }

    /// The process key focus belongs to: the front app, or a non-activating panel or menu that took it.
    func keyFocusPID() -> pid_t? {
        guard let keyFocusProcess else { return nil }
        var psn = [UInt8](repeating: 0, count: Self.serialNumberSize)
        // The second out-parameter is a connection id; the call writes more than it names, so it gets room to spare.
        var connection = [UInt64](repeating: 0, count: 2)
        guard psn.withUnsafeMutableBytes({ target in connection.withUnsafeMutableBytes { keyFocusProcess(target.baseAddress!, $0.baseAddress!) } }) == 0 else { return nil }
        return pid(ofSerialNumber: psn)
    }

    // MARK: Key-focus theft

    /// Theft options AppKit passes when it opens a menu in an app that is not active.
    private static let menuTheftOptions: UInt32 = 0xC80

    func stealKeyFocusID() -> Int32? {
        guard let stealKeyFocus, let mainConnection else { return nil }
        var id: Int32 = 0
        return stealKeyFocus(mainConnection(), Self.menuTheftOptions, &id) == 0 && id != 0 ? id : nil
    }

    /// 0 when the theft was live; nonzero otherwise, including a missing SPI.
    func releaseTheft(id: Int32) -> Int32 { releaseKeyFocus?(id) ?? -1 }
}

/// The 248-byte records WindowServer takes to move key status inside one process. Layout as measured against AppKit and VCL apps.
enum WindowServerRecord {
    static let size = 0xF8
    private static let lengthOffset = 0x04
    private static let kindOffset = 0x08
    private static let windowOffset = 0x3C
    private static let markerOffset = 0x8A
    private static let keyMarkerOffset = 0x3A
    private static let keyFillRange = 0x20..<0x30
    private static let focusKind: UInt8 = 0x0D
    static let makeKeyKinds: [UInt8] = [0x01, 0x02]

    /// `gaining` false is the defocus record.
    static func focus(window: UInt32, gaining: Bool) -> [UInt8] {
        var record = base(kind: focusKind, window: window)
        record[markerOffset] = gaining ? 0x01 : 0x02
        return record
    }

    static func makeKey(window: UInt32, kind: UInt8) -> [UInt8] {
        var record = base(kind: kind, window: window)
        record[keyMarkerOffset] = 0x10
        for index in keyFillRange { record[index] = 0xFF }
        return record
    }

    private static func base(kind: UInt8, window: UInt32) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: size)
        record[lengthOffset] = UInt8(size)
        record[kindOffset] = kind
        withUnsafeBytes(of: window.littleEndian) { record.replaceSubrange(windowOffset..<windowOffset + 4, with: $0) }
        return record
    }
}

/// WindowServer answers 1002 to every record when the process has no usable connection of its own, so the first one is remembered and surfaced.
enum WindowServerHealth {
    static let invalidConnection: Int32 = 1002
    private static let invalid = OSAllocatedUnfairLock(initialState: false)
    static var isInvalid: Bool { invalid.withLock { $0 } }
    static func markInvalid() { invalid.withLock { $0 = true } }
}
