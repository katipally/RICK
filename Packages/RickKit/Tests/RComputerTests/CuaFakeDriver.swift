import Foundation
@testable import RComputer

/// A stand-in for the driver binary: it answers every tool call with `reply` (a whole driver result as JSON) or, without one, with a confirmed echo of the call and one picture.
private let fakeDriver = #"""
#!/usr/bin/python3 -u
import json, os, sys, time
if sys.argv[1] == "serve":
    open(sys.argv[sys.argv.index("--socket") + 1], "w").close()
    time.sleep(600)
for line in sys.stdin:
    message = json.loads(line)
    if "id" not in message:
        continue
    if message["method"] == "initialize":
        result = {"protocolVersion": "2025-06-18", "capabilities": {}, "instructions": "fake driver", "serverInfo": {"name": "fake", "version": "1"}}
    else:
        arguments = json.dumps(message["params"]["arguments"], sort_keys=True, separators=(",", ":"))
        result = {"content": [{"type": "text", "text": message["params"]["name"] + " " + arguments}, {"type": "image", "data": "QUJD", "mimeType": "image/png"}],
                  "structuredContent": {"effect": "confirmed"}}
        if os.path.exists(__file__ + ".reply"):
            result = json.load(open(__file__ + ".reply"))
    print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}), flush=True)
"""#

func withFakeDriver(reply: String? = nil, isolation: isolated (any Actor)? = #isolation, _ body: (CuaDriverHost) async throws -> Void) async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("fake-cua-\(UUID().uuidString)")
    try Data(fakeDriver.utf8).write(to: path)
    if let reply { try Data(reply.utf8).write(to: URL(fileURLWithPath: path.path + ".reply")) }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
    setenv("RICK_CUA_DRIVER_PATH", path.path, 1)
    let host = CuaDriverHost()
    defer { unsetenv("RICK_CUA_DRIVER_PATH"); try? FileManager.default.removeItem(at: path); try? FileManager.default.removeItem(atPath: path.path + ".reply") }
    do { try await body(host) } catch { await host.killNow(); throw error }
    await host.killNow()
}
