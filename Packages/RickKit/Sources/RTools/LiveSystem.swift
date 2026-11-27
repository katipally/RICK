import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import RHome
import os
import RChat
import UserNotifications

public struct LivePasteboard: Pasteboarding {
    public init() {}
    public func read() -> String? { NSPasteboard.general.string(forType: .string) }
    public func write(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

public struct LiveWorkspace: Workspacing {
    private static let appFolders = ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities", "/System/Library/CoreServices"]
    public init() {}

    public func runningApps() -> [AppInfo] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map {
            AppInfo(name: $0.localizedName ?? "App", bundleID: $0.bundleIdentifier ?? "", pid: $0.processIdentifier)
        }
    }

    public func launch(_ nameOrBundleID: String) async throws -> String {
        guard let url = appURL(nameOrBundleID) else {
            throw ChatError.invalidRequest("No app named “\(nameOrBundleID)”. Use apps list for running apps or give the exact name.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        ComputerTrace.focus("LiveSystem.launch openApplication(activates: true)", detail: nameOrBundleID)
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        return app.localizedName ?? nameOrBundleID
    }

    public func bundleID(of nameOrBundleID: String) -> String? { appURL(nameOrBundleID).flatMap { Bundle(url: $0)?.bundleIdentifier } }

    public func terminate(pid: Int32) -> Bool { NSRunningApplication(processIdentifier: pid)?.terminate() ?? false }

    public func open(_ url: URL) async throws {
        ComputerTrace.focus("LiveSystem.open default configuration", detail: url.scheme ?? "")
        _ = try await NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
    }

    public func trash(_ urls: [URL]) async throws -> [URL: URL] { try await NSWorkspace.shared.recycle(urls) }

    public func reveal(_ url: URL) { Task { @MainActor in ComputerTrace.focus("LiveSystem.reveal activateFileViewerSelecting"); NSWorkspace.shared.activateFileViewerSelecting([url]) } }

    private func appURL(_ target: String) -> URL? {
        if target.contains("."), !target.contains(" "), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) { return url }
        let bare = target.hasSuffix(".app") ? String(target.dropLast(4)) : target
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.caseInsensitiveCompare(bare) == .orderedSame }) { return running.bundleURL }
        let folders = Self.appFolders.map { URL(fileURLWithPath: $0) } + [FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications")]
        for folder in folders {
            let apps = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            if let match = apps.first(where: { $0.pathExtension == "app" && $0.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(bare) == .orderedSame }) { return match }
        }
        return nil
    }
}

public struct LiveNotifier: Notifying {
    /// Shows banners even while Rick is the active app.
    private final class Presenter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound] }
    }
    private static let presenter = Presenter()
    public init() {}

    public func post(title: String, body: String) async throws {
        let center = UNUserNotificationCenter.current()
        if center.delegate == nil { center.delegate = Self.presenter }
        if await center.notificationSettings().authorizationStatus == .notDetermined { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional: break
        default: throw ChatError.unavailable("Notifications are off for Rick. Enable them in System Settings > Notifications > Rick.")
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// Ephemeral, cookie-free, cache-free, and answers nothing that identifies the user or Mac.
public struct LiveFetcher: Fetching {
    /// Set around a fetch to judge each redirect to a new site: nil lets it through, a reason stops it and is thrown to the caller.
    @TaskLocal static var judgeRedirect: (@Sendable (String) async -> String?)?

    private final class Guard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let origin: String
        let judge: (@Sendable (String) async -> String?)?
        private let stopped = OSAllocatedUnfairLock<String?>(initialState: nil)
        var reason: String? { stopped.withLock { $0 } }

        init(origin: String, judge: (@Sendable (String) async -> String?)?) { self.origin = origin; self.judge = judge }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, WebGuard.allows(url), await WebGuard.resolvesPublic(url) else { return nil }
            if let host = url.host(percentEncoded: false)?.lowercased(), !LiveFetcher.sameSite(host, origin), let judge, let reason = await judge(host) {
                stopped.withLock { $0 = reason }
                return nil
            }
            return request
        }

    }

    /// The same host, or the same host with or without `www.`.
    static func sameSite(_ a: String, _ b: String) -> Bool { a.trimmingPrefix("www.") == b.trimmingPrefix("www.") }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            "Accept": "text/html,application/xhtml+xml,text/plain,application/json;q=0.9,*/*;q=0.1",
            "Accept-Language": "en-US,en;q=0.9"
        ]
        return configuration
    }

    public init() {}

    public func fetch(_ request: URLRequest, maxBytes: Int) async throws -> FetchedPage {
        guard let url = request.url, await WebGuard.resolvesPublic(url) else { throw ChatError.invalidRequest("That address is not on the public web.") }
        let session = URLSession(configuration: Self.configuration())
        defer { session.finishTasksAndInvalidate() }
        let redirects = Guard(origin: url.host(percentEncoded: false)?.lowercased() ?? "", judge: Self.judgeRedirect)
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
            if let reason = redirects.reason { throw ChatError.invalidRequest("The site redirected. " + reason) }
            var data = Data(), truncated = false
            for try await byte in bytes {
                if data.count >= maxBytes { truncated = true; break }
                data.append(byte)
            }
            let http = response as? HTTPURLResponse
            return FetchedPage(status: http?.statusCode ?? 200, contentType: http?.value(forHTTPHeaderField: "Content-Type") ?? response.mimeType ?? "", data: data, truncated: truncated, retryAfter: HTTPFailure.retryAfter(in: http))
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .dataNotAllowed: throw ChatError.unavailable("No internet connection.")
            case .timedOut: throw TransientFetchError("The site took too long to answer.")
            case .networkConnectionLost, .cannotConnectToHost: throw TransientFetchError("The connection dropped.")
            case .cancelled: throw CancellationError()
            default: throw HostUnreachableError("Could not load the page: \(error.localizedDescription)")
            }
        }
    }
}

public struct LiveSystemControls: SystemControlling {
    /// The virtual main volume, which the built-in and most USB and Bluetooth outputs answer even when they only have per-channel controls.
    private static let virtualMainVolume = AudioObjectPropertySelector(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)

    public init() {}

    private func output() -> AudioObjectID? {
        var id = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    private func read<T: Numeric>(_ selector: AudioObjectPropertySelector) -> T? {
        guard let device = output() else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var value: T = 0, size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectHasProperty(device, &address),
              withUnsafeMutableBytes(of: &value, { AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0.baseAddress!) }) == noErr else { return nil }
        return value
    }

    private func write<T: Numeric>(_ selector: AudioObjectPropertySelector, _ value: T) -> Bool {
        guard let device = output() else { return false }
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue else { return false }
        return withUnsafeBytes(of: value) { AudioObjectSetPropertyData(device, &address, 0, nil, UInt32($0.count), $0.baseAddress!) } == noErr
    }

    public func volume() -> Int? { read(Self.virtualMainVolume).flatMap { (level: Float32) in level.isFinite ? Int((min(max(level, 0), 1) * 100).rounded()) : nil } }
    public func setVolume(_ percent: Int) -> Bool { write(Self.virtualMainVolume, Float32(percent) / 100) }
    public func muted() -> Bool? { read(kAudioDevicePropertyMute).map { (v: UInt32) in v != 0 } }
    public func setMuted(_ on: Bool) -> Bool { write(kAudioDevicePropertyMute, UInt32(on ? 1 : 0)) }

    public func press(_ key: SystemKey, times: Int) throws {
        guard CGPreflightPostEventAccess() || CGRequestPostEventAccess() else {
            throw ChatError.unavailable("Rick is not allowed to press system keys. Enable it in System Settings > Privacy & Security > Accessibility, then try again.")
        }
        for _ in 0..<max(times, 1) {
            switch key {
            case .brightnessUp: aux(2)
            case .brightnessDown: aux(3)
            case .playPause: aux(16)
            case .next: aux(17)
            case .previous: aux(18)
            case .lock:
                let source = CGEventSource(stateID: .hidSystemState)
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: source, virtualKey: 12, keyDown: down)
                    event?.flags = [.maskControl, .maskCommand]
                    event?.post(tap: .cghidEventTap)
                }
            }
        }
    }

    /// A media or brightness key, down then up, as the keyboard sends it.
    private func aux(_ code: Int) {
        for down in [true, false] {
            let state = down ? 0xA : 0xB
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)), timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: (code << 16) | (state << 8), data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }
}
