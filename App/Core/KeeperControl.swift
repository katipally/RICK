import Foundation
import Observation
import RHome
import REngine
import RStore
import Security
import ServiceManagement

/// Rick Keeper, the launch agent that holds the Mac awake for the reasons Rick sends. It is registered while any stay-awake option is on or a keep awake runs, iPhone link or not, and holds nothing without a live reason.
/// Registering is never taken as proof: the job is read back from launchd.
enum KeeperControl {
    static let label = "com.katipally.rick.keeper"
    private static var service: SMAppService { .agent(plistName: label + ".plist") }

    /// Which copy of the app last registered the keeper, so a moved copy registers it again.
    private static let registeredPathKey = "keeperBundlePath"

    /// The keeper's code directory hash when it was registered, so a re-signed keeper registers again.
    private static let registeredSignatureKey = "keeperSignature"

    private static var signature: String? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rick-keeper") as CFURL
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let unique = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    static var isRegistered: Bool { service.status == .enabled || service.status == .requiresApproval }

    /// Waiting for the person to approve the keeper in System Settings > General > Login Items.
    static var needsApproval: Bool { service.status == .requiresApproval }

    /// Registers the keeper, and again when this copy of the app or the keeper's signature is not the one it was registered with.
    @concurrent static func ensureRegistered() async {
        guard !TestRun.isolated else { return }
        let here = Bundle.main.bundleURL.path
        let signed = signature
        let defaults = UserDefaults.standard
        switch service.status {
        case .enabled where defaults.string(forKey: registeredPathKey) == here && defaults.string(forKey: registeredSignatureKey) == signed, .requiresApproval: return
        case .enabled: try? await service.unregister()
        default: break
        }
        do { try service.register() } catch { return RickLog.error("Could not register the keeper: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        defaults.set(here, forKey: registeredPathKey)
        defaults.set(signed, forKey: registeredSignatureKey)
        for _ in 0..<25 {
            if LoginItem.job(label).isHealthy { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        RickLog.error("The keeper is registered but \(LoginItem.job(label).summary, privacy: .public).")
    }

    /// Any stay-awake option is on, or a keep awake asked on the Mac or the iPhone has not ended, so a reason could need the keeper.
    static func wanted(_ settings: RickSettings, manual: Date?) -> Bool { settings.stayReachable || settings.lidAwake || settings.alwaysOn || manual != nil }

    /// Registers the keeper while `wanted`, else removes a registration left over from before.
    @concurrent static func reconcile(wanted: Bool) async {
        if wanted { await ensureRegistered() } else if isRegistered { await unregister() }
    }

    @concurrent static func unregister() async {
        guard !TestRun.isolated else { return }
        do { try await service.unregister() } catch { RickLog.error("Could not unregister the keeper: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        UserDefaults.standard.removeObject(forKey: registeredPathKey)
        UserDefaults.standard.removeObject(forKey: registeredSignatureKey)
    }

    /// Has the keeper let the lid go. Nil when it did, or when this build has no keeper; else why it could not.
    @concurrent static func releaseLid(timeout: Duration = .seconds(5)) async -> String? {
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rick-keeper")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { return nil }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--release-lid"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return error.localizedDescription }
        let deadline = ContinuousClock.now + timeout
        while process.isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        guard !process.isRunning else { process.terminate(); return String(localized: "it did not finish in time") }
        return process.terminationStatus == 0 ? nil : String(localized: "it exited with status \(process.terminationStatus)")
    }
}

/// Why Rick wants the Mac awake now, sent to the keeper whole whenever it changes. A running task holds for about 10 minutes past each look, the iPhone for 10 minutes past
/// its last request or while it is linked (only with Stay reachable on), scheduled work from 2 minutes before it is due until 15 minutes after, and a keep awake until its end.
/// While anything is live it looks again every 4 minutes, so a running task's reason never lapses under it. O(background tasks) per look.
@MainActor final class HoldReasons {
    private static let window: TimeInterval = 600, refresh: TimeInterval = 240, scheduledLead: TimeInterval = 120, scheduledRun: TimeInterval = 900

    private let core: RickCore
    private let hub: KeeperHub
    private var due: Date?
    private var scheduled: HoldReason?
    private var timer: Task<Void, Never>?
    private var watch: Task<Void, Never>?
    private var registration: Task<Void, Never>?
    private var observer: (any NSObjectProtocol)?

    init(core: RickCore, hub: KeeperHub) { self.core = core; self.hub = hub }

    func start() {
        guard watch == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .rickScheduleChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.readAgenda() } }
        let (core, hub) = (core, hub)
        watch = Task { [weak self] in
            for await _ in Observations({ (core.backgroundTasks.items.filter { $0.status == .running }.map(\.id), hub.manualUntil, core.settingsFile.value.stayReachable,
                                           core.settingsFile.value.phoneEnabled, core.phone?.phoneSeen, core.phone?.phoneLinked) }) { self?.look() }
        }
        registration = Task {
            var last: Bool?
            for await wanted in Observations({ KeeperControl.wanted(core.settingsFile.value, manual: hub.manualUntil) }) where wanted != last {
                last = wanted
                await KeeperControl.reconcile(wanted: wanted)
            }
        }
        readAgenda()
    }

    /// Nothing more is held for this run of the app. The keeper stays registered for the next run.
    func stop() {
        watch?.cancel(); timer?.cancel(); registration?.cancel()
        (watch, timer, registration) = (nil, nil, nil)
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
        hub.send([])
    }

    private func readAgenda() {
        let agenda = core.agendaStore
        Task {
            due = try? await agenda.nextDue(after: .now)
            look()
        }
    }

    private func look() {
        guard watch != nil else { return }
        let now = Date.now
        if let manual = hub.manualUntil, manual <= now { hub.keepAwake(until: nil) }
        let reasons = current(now: now)
        hub.send(reasons)
        let wake = [reasons.isEmpty ? nil : now.addingTimeInterval(Self.refresh), due?.addingTimeInterval(-Self.scheduledLead), hub.manualUntil].compactMap { $0 }.filter { $0 > now }.min()
        timer?.cancel()
        timer = nil
        guard let wake else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wake.timeIntervalSinceNow))
            if !Task.isCancelled { self?.readAgenda() }
        }
    }

    /// Ends of running work are rounded up to the next look, so looks within one stretch send the same set and the keeper hears only real changes.
    private func current(now: Date) -> [HoldReason] {
        let horizon = Date(timeIntervalSinceReferenceDate: (now.timeIntervalSinceReferenceDate / Self.refresh).rounded(.up) * Self.refresh + Self.window)
        var reasons = core.backgroundTasks.items.filter { $0.status == .running }.map { HoldReason(id: "task:" + $0.id, kind: .task, label: $0.title, until: horizon) }
        let settings = core.settingsFile.value
        if settings.phoneEnabled, settings.stayReachable, let phone = core.phone {
            let until = phone.phoneLinked ? horizon : phone.phoneSeen.map { $0.addingTimeInterval(Self.window) } ?? .distantPast
            if until > now { reasons.append(HoldReason(id: "phone", kind: .phone, label: String(localized: "your iPhone"), until: until)) }
        }
        if let due, due.timeIntervalSince(now) <= Self.scheduledLead {
            scheduled = HoldReason(id: "scheduled", kind: .scheduled, label: String(localized: "scheduled work"), until: due.addingTimeInterval(Self.scheduledRun))
        }
        if let scheduled, scheduled.until > now { reasons.append(scheduled) }
        if let manual = hub.manualUntil, manual > now { reasons.append(HoldReason(id: "manual", kind: .manual, label: String(localized: "your keep awake"), until: manual)) }
        return reasons
    }
}
