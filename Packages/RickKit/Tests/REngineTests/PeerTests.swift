import Darwin
import Foundation
import Testing
@testable import REngine
@testable import REngineWire

/// Runs `/usr/bin/nc -U` as a separate, differently signed process and returns what the engine sent back before closing.
private func ncReply(_ path: String) async throws -> String {
    signal(SIGPIPE, SIG_IGN)
    let process = Process(), input = Pipe(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
    process.arguments = ["-U", path]
    process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
    try process.run()
    input.fileHandleForWriting.write(try Frame.hello(proto: 1, client: "nc").line())
    let reply = Task.detached { output.fileHandleForReading.readDataToEndOfFile() }
    try await Task.sleep(for: .seconds(1))
    process.terminate()
    return String(decoding: await reply.value, as: UTF8.self)
}

@Test @MainActor func aClientWhoseSignatureMatchesIsGreeted() async throws {
    let rig = try Rig(policy: .identifier("com.apple.nc"))
    #expect(try await ncReply(rig.path).contains("helloAck"))
    await rig.stop()
}

@Test @MainActor func aProcessWithTheWrongIdentityIsRefusedBeforeAnyByteIsRead() async throws {
    let rig = try Rig(policy: .identifier("com.katipally.rick"))
    #expect(try await ncReply(rig.path).isEmpty)
    await #expect(throws: ClientError.self) { try await EngineClient.connect(path: rig.path, name: "test") }
    await rig.stop()
}

@Test @MainActor func anUnsignedOrAdHocClientFailsTheTeamRequirement() async throws {
    let team = PeerPolicy.requirement(#"anchor apple generic and certificate leaf[subject.OU] = "A9P2388PHM" and identifier "com.katipally.rick.cli""#, description: "team")
    let rig = try Rig(policy: team)
    await #expect(throws: ClientError.self) { try await EngineClient.connect(path: rig.path, name: "test") }
    await rig.stop()
}

@Test @MainActor func aBuildWithoutATeamRefusesEveryoneAndSaysSo() async throws {
    // swift test runs unsigned, so the same-team policy has no team to match. A signed build needs the real check.
    let policy = await PeerPolicy.sameTeam(identifiers: ["com.katipally.rick", "com.katipally.rick.cli"])
    if PeerPolicy.ownTeam() == nil { #expect(policy.description == PeerPolicy.unsignedBuild && policy.description.contains("unsigned or ad-hoc") && policy.description.contains("signed build")) } else { #expect(policy.description.hasPrefix("team ")) }
    let rig = try Rig(policy: PeerPolicy.ownTeam() == nil ? policy : .denyAll)
    await #expect(throws: ClientError.self) { try await EngineClient.connect(path: rig.path, name: "test") }
    await rig.stop()
}

@Test func anInvalidRequirementRefusesEveryone() {
    #expect(PeerPolicy.requirement("this is not a requirement", description: "bad").description == PeerPolicy.denyAll.description)
}

/// Reading the signing identity verifies the signature chain, which Security refuses to do on the main thread: these must stay callable from a detached task, so a main-actor annotation would not compile.
@Test func theSigningIdentityReadsAreNotMainActorIsolated() async {
    let (team, identifier) = await Task.detached { (PeerPolicy.ownTeam(), PeerPolicy.ownIdentifier()) }.value
    #expect(team == nil || identifier != nil)
}
