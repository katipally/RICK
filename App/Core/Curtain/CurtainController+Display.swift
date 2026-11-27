import AppKit
import RHome

extension CurtainController {
    /// The panel's size and scale, read while it is on, since a shut lid takes the panel away before a virtual display has to match it.
    func remember() {
        guard !lidClosed, let screen = NSScreen.screens.first(where: { $0.displayID.map { CGDisplayIsBuiltin($0) != 0 } ?? false }) ?? NSScreen.main,
              let id = screen.displayID, let mode = CGDisplayCopyDisplayMode(id) else { return }
        let points = CGSize(width: mode.width, height: mode.height)
        let physical = CGDisplayScreenSize(id)
        native = (CGSize(width: mode.pixelWidth, height: mode.pixelHeight), points, physical.width > 0 ? physical : CGSize(width: points.width * 25.4 / 72, height: points.height * 25.4 / 72), mode.refreshRate)
    }

    var hasExternalDisplay: Bool { NSScreen.screens.contains { $0.displayID.map { CGDisplayIsBuiltin($0) == 0 } ?? false } }

    /// One black window per display, over everything and over every Space. It takes no mouse events, so the agent's clicks reach the apps under it.
    func fitWindows() {
        var fitted: [CGDirectDisplayID: NSWindow] = [:]
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            let window = windows[id] ?? makeWindow()
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
            fitted[id] = window
        }
        windows.filter { fitted[$0.key] == nil }.values.forEach { $0.close() }
        windows = fitted
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.ignoresMouseEvents = true
        // ScreenCaptureKit may not honor this on every macOS, so Rick's captures also exclude Rick's own process, and the driver excludes windows at this level.
        window.sharingType = .none
        return window
    }

    /// The one virtual display that gives the Mac a screen under a shut lid. Never a second one: ScreenCaptureKit misreports with several (FB17797423).
    func makeVirtualDisplay() -> Bool {
        guard virtual == nil else { return true }
        guard let display = createVirtualDisplay() else {
            RickLog.error("Curtain mode could not make a virtual display, so it waits for the lid to open.")
            return false
        }
        virtual = display
        return true
    }

    /// CGVirtualDisplay is private SPI, so every class and call is resolved at run time and a macOS without it answers nil. Its init methods take numbers, which only a typed `objc_msgSend` can pass.
    private func createVirtualDisplay() -> NSObject? {
        guard let native, let send = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend"),  // RTLD_DEFAULT
              let descriptorType = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type, let settingsType = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode"), let displayClass = NSClassFromString("CGVirtualDisplay") else { return nil }
        let allocate = unsafeBitCast(send, to: (@convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>).self)
        let initMode = unsafeBitCast(send, to: (@convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?).self)
        let initDisplay = unsafeBitCast(send, to: (@convention(c) (AnyObject, Selector, AnyObject) -> Unmanaged<AnyObject>?).self)
        let alloc = NSSelectorFromString("alloc")
        // `init` consumes the allocated object and returns it retained, so the result is adopted, not retained again.
        guard let mode = initMode(allocate(modeClass, alloc).takeUnretainedValue(), NSSelectorFromString("initWithWidth:height:refreshRate:"), UInt32(native.points.width), UInt32(native.points.height),
                                  native.hertz > 0 ? native.hertz : 60)?.takeRetainedValue() else { return nil }
        let descriptor = descriptorType.init()
        descriptor.setValue("Rick curtain", forKey: "name")
        descriptor.setValue(UInt32(native.pixels.width), forKey: "maxPixelsWide")
        descriptor.setValue(UInt32(native.pixels.height), forKey: "maxPixelsHigh")
        descriptor.setValue(NSValue(size: native.millimeters), forKey: "sizeInMillimeters")
        descriptor.setValue(0x5249, forKey: "vendorID")
        descriptor.setValue(0x4B43, forKey: "productID")
        descriptor.setValue(1, forKey: "serialNum")
        descriptor.setValue(DispatchQueue.main, forKey: "queue")
        descriptor.setValue(Self.endHandler(self), forKey: "terminationHandler")
        let settings = settingsType.init()
        settings.setValue(native.pixels.width > native.points.width ? 1 : 0, forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")
        guard let display = initDisplay(allocate(displayClass, alloc).takeUnretainedValue(), NSSelectorFromString("initWithDescriptor:"), descriptor)?.takeRetainedValue() as? NSObject else { return nil }
        // applySettings: answers a BOOL, which `perform` would misread as an object, so only the display's ID says whether it took.
        _ = display.perform(NSSelectorFromString("applySettings:"), with: settings)
        guard let id = display.value(forKey: "displayID") as? UInt32, id != 0 else { return nil }
        return display
    }

    /// Nonisolated, since the system calls it on its own queue; it hops to the main actor.
    nonisolated private static func endHandler(_ controller: CurtainController) -> AnyObject {
        let ended: @convention(block) (AnyObject?, AnyObject?) -> Void = { [weak controller] _, _ in Task { @MainActor in controller?.virtualDisplayEnded() } }
        return ended as AnyObject
    }

    /// The system ended the virtual display: make it again, or ask for the lid to open if that fails.
    private func virtualDisplayEnded() {
        guard virtual != nil else { return }
        RickLog.error("The curtain's virtual display ended.")
        virtual = nil
        fit()
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
}
