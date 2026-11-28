import AppKit
import CoreGraphics
import Foundation
import ImageIO
import RChat
import ScreenCaptureKit

/// One still of a display or of a task's window, for the iPhone's "View screen". Both look only while the driver is idle, so a model's call never queues behind a look.
public enum ScreenView {
    /// Why nothing was captured, as the state the phone shows. `gone` is a task window that closed.
    public enum Refusal: Error, Sendable { case noPermission, sensitive, locked, gone }

    public struct Still: @unchecked Sendable {
        public let image: CGImage
        public let app: String?
        public let title: String?
    }

    private static var locked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }

    /// The display under `target`'s window, else the main one.
    static func nearest(to target: TaskControl.Target?, in content: SCShareableContent) -> SCDisplay? {
        let middle = target.flatMap { WindowCatalog.window(id: $0.windowID) }.map { CGPoint(x: $0.bounds.midX, y: $0.bounds.midY) }
        return middle.flatMap { point in content.displays.first { $0.frame.contains(point) } } ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first
    }

    /// All of `display` except Rick and the apps `SensitiveApps.hiddenApps` names.
    static func filter(for display: SCDisplay, in content: SCShareableContent) -> SCContentFilter {
        SCContentFilter(display: display, excludingApplications: SensitiveApps.hiddenApps(in: content, ownPID: ProcessInfo.processInfo.processIdentifier), exceptingWindows: [])
    }

    /// Why a look at `target`'s window, or at the display when it is nil, is refused right now. It reads only the system, so it is cheap enough to ask every second.
    @concurrent public static func refusal(window target: TaskControl.Target?) async -> Refusal? {
        guard CGPreflightScreenCaptureAccess() else { return .noPermission }
        guard !locked else { return .locked }
        if let target {
            guard let record = WindowCatalog.window(id: target.windowID) else { return .gone }
            let bundleID = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier ?? ""
            return LiveWindow.refusal(pid: target.pid, ownPID: ProcessInfo.processInfo.processIdentifier, bundleID: bundleID, name: record.appName, title: record.title.isEmpty ? nil : record.title) == nil ? nil : .sensitive
        }
        let front = await MainActor.run { NSWorkspace.shared.frontmostApplication.map { (bundleID: $0.bundleIdentifier ?? "", name: $0.localizedName ?? "") } }
        return front.map { SensitiveApps.covers(bundleID: $0.bundleID, name: $0.name) } == true ? .sensitive : nil
    }

    /// The display under `target`'s window, else the main one, without Rick (the curtain with it) or any sensitive app. Nil while the driver is busy: ScreenCaptureKit is not asked
    /// then, so no capture worker is held while the driver captures. The longest side is at most `maxEdge`.
    @concurrent public static func display(near target: TaskControl.Target?, maxEdge: Int, host: DriverHost = .shared) async throws -> Still? {
        guard await !host.isBusy else { return nil }
        guard CGPreflightScreenCaptureAccess() else { throw Refusal.noPermission }
        guard !locked else { throw Refusal.locked }
        let front = await MainActor.run { NSWorkspace.shared.frontmostApplication.map { (bundleID: $0.bundleIdentifier ?? "", name: $0.localizedName ?? "") } }
        if let front, SensitiveApps.covers(bundleID: front.bundleID, name: front.name) { throw Refusal.sensitive }
        let content = try await ScreenshotTimeout.content(excludingDesktopWindows: true, onScreenWindowsOnly: true)
        guard let display = nearest(to: target, in: content) else { throw SoftFailure("No display is available to capture.") }
        let filter = filter(for: display, in: content)
        let scale = CGFloat(filter.pointPixelScale)
        let pixels = CGSize(width: display.frame.width * scale, height: display.frame.height * scale)
        let ratio = min(1, CGFloat(maxEdge) / max(pixels.width, pixels.height, 1))
        let image = try await ScreenshotTimeout.captureImage(filter, .still(width: max(1, Int(pixels.width * ratio)), height: max(1, Int(pixels.height * ratio))))
        return Still(image: image, app: front?.name, title: nil)
    }

    /// The task's window through the driver (`LiveWindow`): nil while the driver is busy. O(pixels) to decode.
    @concurrent public static func window(_ target: TaskControl.Target, maxEdge: Int, host: DriverHost = .shared) async throws -> Still? {
        guard CGPreflightScreenCaptureAccess() else { throw Refusal.noPermission }
        guard !locked else { throw Refusal.locked }
        guard let record = WindowCatalog.window(id: target.windowID) else { throw Refusal.gone }
        let bundleID = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier ?? ""
        guard LiveWindow.refusal(pid: target.pid, ownPID: ProcessInfo.processInfo.processIdentifier, bundleID: bundleID, name: record.appName, title: record.title.isEmpty ? nil : record.title) == nil else {
            throw Refusal.sensitive
        }
        guard let shot = try await LiveWindow.shot(of: target, maxEdge: maxEdge, host: host),
              let image = CGImageSourceCreateWithData(shot.png as CFData, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) else { return nil }
        return Still(image: image, app: shot.appName, title: record.title.isEmpty ? nil : record.title)
    }
}
