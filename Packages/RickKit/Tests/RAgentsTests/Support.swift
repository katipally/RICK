import Darwin
import Foundation
import os
import RAgents
import RChat
import RHome
import RTestSupport

/// Two fake CLIs in a temp folder. Their behavior comes from the `mode` file beside them, because the real adapters scrub the environment.
final class FakeCLIs: @unchecked Sendable {
    let dir: URL
    var claude: URL { dir.appendingPathComponent("claude") }
    var codex: URL { dir.appendingPathComponent("codex") }

    init(mode: String = "ok") throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fk" + UUID().uuidString.prefix(8), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, body) in [("claude", Self.claudeScript), ("codex", Self.codexScript)] {
            let url = dir.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        set(mode)
    }

    func set(_ mode: String) { try? mode.write(to: dir.appendingPathComponent("mode"), atomically: true, encoding: .utf8) }
    func put(_ name: String, _ text: String = "") { try? text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    func read(_ name: String) -> String { (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "" }
    func pid(_ name: String) -> pid_t? { Int32(read(name).trimmingCharacters(in: .whitespacesAndNewlines)) }
    func remove() { try? FileManager.default.removeItem(at: dir) }

    static let claudeScript = #"""
    #!/bin/sh
    dir=$(cd "$(dirname "$0")" && pwd)
    mode=$(cat "$dir/mode" 2>/dev/null || echo ok)
    case "$1" in
      --version) echo "9.9.9 (Claude Code)"; exit 0;;
      auth) if [ "$mode" = loggedout ]; then echo '{"loggedIn":false}'; else echo '{"loggedIn":true}'; fi; exit 0;;
    esac
    printf '%s\n' "$@" > "$dir/argv.txt"
    env > "$dir/env.txt"
    pwd > "$dir/cwd.txt"
    cat > "$dir/stdin.txt"
    echo $$ > "$dir/pid"
    sid=11111111-1111-1111-1111-111111111111
    init='{"type":"system","subtype":"init","session_id":"'$sid'","permissionMode":"default"}'
    case "$mode" in
      bypassPermissions|acceptEdits|auto|dontAsk) echo '{"type":"system","subtype":"init","session_id":"s","permissionMode":"'$mode'"}'; sleep 600 & echo $! > "$dir/grandchild"; wait;;
      crash) echo "$init"; echo "boom: out of cheese" >&2; exit 3;;
      hang) echo "$init"; sleep 600 & echo $! > "$dir/grandchild"; wait;;
      flood) echo "$init"; yes '{"type":"x","pad":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}';;
      longline) echo "$init"; head -c 3000000 /dev/zero | tr '\0' 'a'; echo
        echo '{"type":"result","subtype":"success","is_error":false,"result":"survived","session_id":"'$sid'"}';;
      autherror) echo "$init"; echo '{"type":"result","subtype":"success","is_error":true,"result":"Not logged in. Please run /login","session_id":"'$sid'"}';;
      *) echo "$init"
         echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hel"}}}'
         echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"lo"}}}'
         echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Hello"},{"type":"tool_use","id":"tu1","name":"Bash","input":{"command":"ls"}}]}}'
         while [ -f "$dir/hold" ] && [ ! -f "$dir/go" ]; do sleep 0.05; done
         echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu1","content":"a.txt","is_error":false}]}}'
         echo '{"type":"result","subtype":"success","is_error":false,"result":"Hello","session_id":"'$sid'"}';;
    esac
    """#

    static let codexScript = #"""
    #!/usr/bin/python3
    import sys, json, os, time, subprocess
    d = os.path.dirname(os.path.abspath(__file__))
    def rd(name, default=''):
        try: return open(d + '/' + name).read().strip()
        except OSError: return default
    m = rd('mode', 'ok')
    a = sys.argv[1:]
    if a == ['--version']: print('codex-cli 9.9.9'); sys.exit(0)
    if a == ['login', 'status']:
        if m == 'loggedout': print('Not logged in'); sys.exit(1)
        print('Logged in using ChatGPT'); sys.exit(0)
    open(d + '/argv.txt', 'w').write('\n'.join(a))
    open(d + '/env.txt', 'w').write(json.dumps(dict(os.environ)))
    open(d + '/pid', 'w').write(str(os.getpid()))
    def send(o): sys.stdout.write(json.dumps(o) + '\n'); sys.stdout.flush()
    base = {'threadId': 'thr_1', 'turnId': 'turn_1'}
    for line in sys.stdin:
        msg = json.loads(line)
        method, ident = msg.get('method'), msg.get('id')
        if method == 'initialize': send({'id': ident, 'result': {}})
        elif method == 'account/read':
            send({'id': ident, 'result': {'account': None if m == 'loggedout' else {'type': 'apiKey'}, 'requiresOpenaiAuth': True}})
        elif method in ('thread/start', 'thread/resume'):
            open(d + '/thread.json', 'w').write(json.dumps(msg['params']))
            send({'id': ident, 'result': {'approvalPolicy': 'never' if m == 'weakpolicy' else 'on-request', 'approvalsReviewer': 'user', 'sandbox': {'type': 'workspaceWrite'}, 'thread': {'id': 'thr_1'}}})
        elif method == 'turn/start':
            open(d + '/turn.json', 'w').write(json.dumps(msg['params']))
            send({'id': ident, 'result': {'turn': {'id': 'turn_1', 'items': [], 'status': 'inProgress'}}})
            if m == 'crash':
                sys.stderr.write('codex exploded\n'); sys.exit(2)
            if m == 'hang':
                g = subprocess.Popen(['sleep', '600']); open(d + '/grandchild', 'w').write(str(g.pid)); time.sleep(600)
            cmd = rd('command', 'ls -la')
            send({'method': 'item/started', 'params': dict(base, startedAtMs=0, item={'type': 'commandExecution', 'id': 'c1', 'command': cmd, 'status': 'inProgress'})})
            send({'id': 900, 'method': 'item/commandExecution/requestApproval', 'params': dict(base, itemId='c1', command=cmd, startedAtMs=0)})
        elif ident == 900 and method is None:
            decision = msg['result']['decision']
            open(d + '/decision.txt', 'w').write(decision)
            ok = decision == 'accept'
            send({'method': 'item/completed', 'params': dict(base, completedAtMs=0, item={'type': 'commandExecution', 'id': 'c1', 'command': 'x', 'status': 'completed' if ok else 'declined', 'aggregatedOutput': 'out' if ok else '', 'exitCode': 0 if ok else None})})
            send({'method': 'item/agentMessage/delta', 'params': dict(base, itemId='m1', delta='Done')})
            send({'method': 'item/agentMessage/delta', 'params': dict(base, itemId='m1', delta=' now')})
            send({'method': 'item/completed', 'params': dict(base, completedAtMs=0, item={'type': 'agentMessage', 'id': 'm1', 'text': 'Done now'})})
            send({'method': 'turn/completed', 'params': {'threadId': 'thr_1', 'turn': {'id': 'turn_1', 'items': [], 'status': 'completed'}}})
    """#
}

@MainActor final class Answering: ApprovalPresenter {
    var decision: ApprovalDecision
    var delay: Duration
    private(set) var asked: [ApprovalRequest] = []
    init(_ decision: ApprovalDecision, after delay: Duration = .zero) { self.decision = decision; self.delay = delay }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        asked.append(request)
        try? await Task.sleep(for: delay)
        return decision
    }
}

final class MemoryAudit: AuditLogging {
    private let rows = OSAllocatedUnfairLock(initialState: [AuditEntry]())
    var entries: [AuditEntry] { rows.withLock { $0 } }
    func append(_ entry: AuditEntry) async throws -> Int64 { rows.withLock { $0.append(entry); return Int64($0.count) } }
}

final class Events: Sendable {
    private let items = OSAllocatedUnfairLock(initialState: [RickEvent]())
    var all: [RickEvent] { items.withLock { $0 } }
    func add(_ event: RickEvent) { items.withLock { $0.append(event) } }
    var notices: [String] { all.compactMap { if case .notice(let text) = $0 { text } else { nil } } }
    var text: String { all.reduce("") { if case .textSnapshot(let text) = $1 { text } else { $0 } } }
}

@MainActor func makeApprover(_ presenter: any ApprovalPresenter, audit: MemoryAudit, timeout: Duration = .seconds(30)) -> Approver {
    let url = TestScratch.url("rick-agents-\(UUID().uuidString).json")
    let settings = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    try? settings.update { $0.approvalMode = .askOnce }
    return Approver(settings: settings, presenter: presenter, audit: audit, timeout: timeout, sessionPass: .declined)
}

func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }
/// True once the process is gone, or was never started (no pid recorded).
func gone(_ pid: pid_t?) -> Bool { pid.map { $0 > 1 && !alive($0) } ?? true }

func waitUntil(_ timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + timeout
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}
