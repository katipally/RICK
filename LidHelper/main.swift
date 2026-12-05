import Foundation
import os
import RPower
import Security

private let log = Logger(subsystem: "com.katipally.rick.lidhelper", category: "listener")

final class Session: NSObject, LidHelperProtocol, @unchecked Sendable {
    private let arm: Arm
    init(arm: Arm) { self.arm = arm }

    func setLidAwake(_ on: Bool, leaseSeconds: Int, reply: @escaping (Bool, String?) -> Void) {
        let result = arm.set(on, lease: leaseSeconds, by: ObjectIdentifier(self))
        reply(result.ok, result.error)
    }

    func status(reply: @escaping (Bool, Date?) -> Void) {
        let current = arm.status()
        reply(current.on, current.leaseEnds)
    }

    func scheduleWake(_ at: Date?, reply: @escaping (Bool, String?) -> Void) {
        if let at, !LidHelperRules.acceptsWake(at) { return reply(false, "A wake takes a time between now and a week ahead.") }
        reply(Pmset.scheduleWake(at), nil)
    }
}

/// With no team there is nobody to compare a caller to, so an unsigned build refuses every connection.
final class Gate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let arm: Arm
    private let team: String?
    init(arm: Arm, team: String?) { self.arm = arm; self.team = team }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard team != nil else {
            log.error("Refused a connection: this helper has no signing team")
            return false
        }
        let session = Session(arm: arm)
        let id = ObjectIdentifier(session)
        connection.exportedInterface = NSXPCInterface(with: (any LidHelperProtocol).self)
        connection.exportedObject = session
        connection.invalidationHandler = { [arm] in arm.release(by: id) }
        connection.resume()
        return true
    }
}

/// Reading the team verifies the signature chain, which Security refuses to do on the main thread.
@concurrent func ownTeam() async -> String? {
    var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
    return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
}

let arm = Arm()
arm.resetNow()
// launchd sends SIGTERM when the helper is unregistered or stopped, and a stopped helper is not relaunched to reset at its next start.
signal(SIGTERM, SIG_IGN)
let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminate.setEventHandler { [arm] in arm.resetNow(); exit(0) }
terminate.resume()
let listener = NSXPCListener(machServiceName: PowerIdentity.lidHelperService)
var gate: Gate?

Task { @MainActor in
    let team = await ownTeam()
    gate = Gate(arm: arm, team: team)
    listener.delegate = gate
    if let team {
        listener.setConnectionCodeSigningRequirement("anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (identifier \"\(PowerIdentity.keeperBundleID)\" or identifier \"\(PowerIdentity.appBundleID)\")")
    } else {
        log.error("This helper has no signing team, so it refuses every connection")
    }
    listener.resume()
}
RunLoop.main.run()
