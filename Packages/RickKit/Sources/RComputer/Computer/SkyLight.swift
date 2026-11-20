import CoreGraphics
import Darwin
import Foundation
import os

/// Private WindowServer entry points, each resolved once by name. Any of them can be missing on a given system, so every user has a fallback
/// or a refusal. The pointers are C function addresses that capture nothing, which is why sharing them across threads is safe.
struct SkyLightSymbols: @unchecked Sendable {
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
    typealias SetFrontProcess = @convention(c) (UnsafeRawPointer, UInt32, UInt32) -> Int32
    typealias HardwareCapture = @convention(c) (Int32, UnsafeMutablePointer<UInt32>, Int32, UInt32) -> Unmanaged<CFArray>?
    typealias TapCallback = @convention(c) (UnsafeMutableRawPointer?, UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    typealias SpacesForWindows = @convention(c) (UInt32, Int32, CFArray) -> Unmanaged<CFArray>?
    typealias ActiveSpace = @convention(c) (UInt32) -> UInt64
    typealias CreateTapForPid = @convention(c) (pid_t, UInt32, UInt32, UInt64, TapCallback, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?

    static let system = SkyLightSymbols()

    let getIntegerField: GetIntegerField?
    let mainConnection: MainConnection?
    let windowOwner: WindowOwner?
    let connectionPSN: ConnectionPSN?
    let processForPID: ProcessForPID?
    /// Delivers a key-window record to one process without activating it or raising a window.
    let postEventRecord: PostEventRecord?
    let frontProcess: FrontProcess?
    /// Makes one window's process the front without raising its other windows.
    let setFrontProcess: SetFrontProcess?
    /// A window's backing store, which is there even when the window is on another Space.
    let hardwareCapture: HardwareCapture?
    let stealKeyFocus: StealKeyFocus?
    let releaseKeyFocus: ReleaseKeyFocus?
    let keyFocusProcess: KeyFocusProcess?
    let processPID: ProcessPID?
    let createTapForPid: CreateTapForPid?
    /// The Spaces a window is on, and the Space the user is looking at.
    let spacesForWindows: SpacesForWindows?
    let activeSpace: ActiveSpace?

    private static let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"

    init(handles: [UnsafeMutableRawPointer] = [dlopen(Self.path, RTLD_LAZY | RTLD_GLOBAL), dlopen(nil, RTLD_NOW)].compactMap { $0 }) {
        getIntegerField = Self.resolve(["CGEventGetIntegerValueField"], in: handles)
        mainConnection = Self.resolve(["CGSMainConnectionID"], in: handles)
        windowOwner = Self.resolve(["SLSGetWindowOwner"], in: handles)
        connectionPSN = Self.resolve(["SLSGetConnectionPSN"], in: handles)
        processForPID = Self.resolve(["GetProcessForPID"], in: handles)
        postEventRecord = Self.resolve(["SLPSPostEventRecordTo"], in: handles)
        frontProcess = Self.resolve(["_SLPSGetFrontProcess"], in: handles)
        setFrontProcess = Self.resolve(["SLPSSetFrontProcessWithOptions"], in: handles)
        hardwareCapture = Self.resolve(["SLSHWCaptureWindowList", "CGSHWCaptureWindowList"], in: handles)
        stealKeyFocus = Self.resolve(["SLPSStealKeyFocusReturningID"], in: handles)
        releaseKeyFocus = Self.resolve(["SLPSReleaseKeyFocusWithID"], in: handles)
        keyFocusProcess = Self.resolve(["SLPSGetKeyFocusProcess"], in: handles)
        processPID = Self.resolve(["GetProcessPID"], in: handles)
        createTapForPid = Self.resolve(["CGEventTapCreateForPid"], in: handles)
        spacesForWindows = Self.resolve(["SLSCopySpacesForWindows"], in: handles)
        activeSpace = Self.resolve(["SLSGetActiveSpace"], in: handles)
    }

    private static func resolve<T>(_ names: [String], in handles: [UnsafeMutableRawPointer]) -> T? {
        for name in names {
            for handle in handles {
                if let address = dlsym(handle, name) { return unsafeBitCast(address, to: T.self) }
            }
        }
        return nil
    }

    var canGuardKeyFocus: Bool {
        stealKeyFocus != nil && releaseKeyFocus != nil && mainConnection != nil && keyFocusProcess != nil && processPID != nil && createTapForPid != nil
    }

    /// Every Space, in the mask `SLSCopySpacesForWindows` takes.
    private static let allSpaces: Int32 = 7

    /// The Space the user is looking at. Nil where WindowServer cannot say.
    var currentSpaceID: Int? {
        guard let activeSpace, let mainConnection else { return nil }
        return Int(activeSpace(mainConnection()))
    }

    /// The Spaces `window` is on: one for an ordinary window, none for one that is closed, several for one shown on every Space. Nil where WindowServer cannot say.
    func spaceIDs(of window: Int) -> [Int]? {
        guard let spacesForWindows, let mainConnection else { return nil }
        let listed = [NSNumber(value: window)] as CFArray
        return (spacesForWindows(mainConnection(), Self.allSpaces, listed)?.takeRetainedValue() as? [NSNumber])?.map(\.intValue)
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

    /// `kCPSNoWindows`: the exact window's process comes forward and its other windows stay where they are.
    static let frontOptions: UInt32 = 0x400

    /// `kCPSUserGenerated`: the request the Dock and Cmd-Tab send. WindowServer orders the window in and switches to its Space, which `kCPSNoWindows` never does.
    static let userFrontOptions: UInt32 = 0x200

    /// The OSStatus of the request, 0 when WindowServer took it; nil when the SPI is missing. `window` 0 names no window, as when the front goes back to a process.
    func setFront(_ psn: [UInt8], window: UInt32, options: UInt32 = SkyLightSymbols.frontOptions) -> Int32? {
        guard let setFrontProcess else { return nil }
        return psn.withUnsafeBytes { setFrontProcess($0.baseAddress!, window, options) }
    }

    /// Makes `window` its app's key window with the make-key pair; the last status, nil when the SPI or the process serial number is missing.
    func makeKey(window: UInt32, pid: pid_t) -> Int32? {
        guard let psn = serialNumber(window: window, pid: pid) else { return nil }
        var status: Int32?
        for kind in WindowServerRecord.makeKeyKinds {
            status = post(record: WindowServerRecord.makeKey(window: window, kind: kind), to: psn)
            if status != 0 { break }
        }
        return status
    }

    /// Clip-shape and backing-store-resolution flags of `SLSHWCaptureWindowList`.
    private static let captureOptions: UInt32 = (1 << 11) | (1 << 8)

    /// One window's pixels without switching Spaces, ordering windows or activating anything. Nil when the SPI is missing or WindowServer returns no image.
    func captureWindow(_ window: UInt32) -> CGImage? {
        guard let hardwareCapture, let mainConnection else { return nil }
        var id = window
        guard let images = hardwareCapture(Int32(bitPattern: mainConnection()), &id, 1, Self.captureOptions)?.takeRetainedValue() as? [AnyObject],
              let first = images.first, CFGetTypeID(first) == CGImage.typeID else { return nil }
        return unsafeDowncast(first, to: CGImage.self)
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
    private static let keyMarkerOffset = 0x3A
    private static let keyFillRange = 0x20..<0x30
    static let makeKeyKinds: [UInt8] = [0x01, 0x02]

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
