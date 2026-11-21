import CoreGraphics
import Darwin
import Foundation

/// Private WindowServer entry points, each resolved once by name. Either can be missing on a given system, so every user has a fallback
/// or a refusal. The pointers are C function addresses that capture nothing, which is why sharing them across threads is safe.
struct SkyLightSymbols: @unchecked Sendable {
    typealias MainConnection = @convention(c) () -> UInt32
    typealias HardwareCapture = @convention(c) (Int32, UnsafeMutablePointer<UInt32>, Int32, UInt32) -> Unmanaged<CFArray>?

    static let system = SkyLightSymbols()

    let mainConnection: MainConnection?
    /// A window's backing store, which is there even when the window is on another Space.
    let hardwareCapture: HardwareCapture?

    private static let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"

    init(handles: [UnsafeMutableRawPointer] = [dlopen(Self.path, RTLD_LAZY | RTLD_GLOBAL), dlopen(nil, RTLD_NOW)].compactMap { $0 }) {
        mainConnection = Self.resolve(["CGSMainConnectionID"], in: handles)
        hardwareCapture = Self.resolve(["SLSHWCaptureWindowList", "CGSHWCaptureWindowList"], in: handles)
    }

    private static func resolve<T>(_ names: [String], in handles: [UnsafeMutableRawPointer]) -> T? {
        for name in names {
            for handle in handles {
                if let address = dlsym(handle, name) { return unsafeBitCast(address, to: T.self) }
            }
        }
        return nil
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
}
