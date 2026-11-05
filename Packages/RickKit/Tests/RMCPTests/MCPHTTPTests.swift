import Foundation
import Testing
@testable import RChat
@testable import RMCP

@Test func mcpHTTPAcceptsJSONAndSSEWith2026Metadata() async throws {
    let portFile = FileManager.default.temporaryDirectory.appendingPathComponent("rick-mcp-port-\(UUID().uuidString)")
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    child.arguments = ["-u", "-c", #"""
import sys, json, http.server, os
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_POST(self):
        msg = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        params = msg.get('params', {})
        modern = self.headers.get('MCP-Protocol-Version') == '2026-07-28'
        if modern:
            assert self.headers['Mcp-Method'] == msg['method']
            assert params['_meta']['io.modelcontextprotocol/protocolVersion'] == '2026-07-28'
            assert params['_meta']['io.modelcontextprotocol/clientCapabilities'] == {}
        elif msg['method'] != 'initialize':
            assert self.headers['Mcp-Session-Id'] == 'rick-http-fixture-session'
        if msg['method'] == 'notifications/initialized':
            self.send_response(202); self.end_headers(); return
        if msg['method'] == 'initialize':
            result = {'protocolVersion':params['protocolVersion'],'capabilities':{'tools':{}},'serverInfo':{'name':'HTTP fixture','version':'1'}}
            body = json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}).encode()
            self.send_response(200); self.send_header('Content-Type','application/json')
            self.send_header('Mcp-Session-Id','rick-http-fixture-session')
        elif msg['method'] == 'tools/list':
            result = {'resultType':'complete','tools':[{'name':'echo','description':'HTTP echo','inputSchema':{'type':'object'}}]}
            body = json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}).encode()
            self.send_response(200); self.send_header('Content-Type','application/json')
        else:
            result = {'resultType':'complete','content':[{'type':'text','text':'HTTP verified'}]}
            body = ('event: message\r\ndata: '+json.dumps({'jsonrpc':'2.0','method':'notifications/progress','params':{}})+'\r\n\r\ndata: '+json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result})+'\r\n\r\n').encode()
            self.send_response(200); self.send_header('Content-Type','text/event-stream')
        self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body); self.wfile.flush()
server = http.server.HTTPServer(('127.0.0.1',0), Handler)
with open(sys.argv[1]+'.tmp','w') as f: f.write(str(server.server_port))
os.replace(sys.argv[1]+'.tmp', sys.argv[1])
server.serve_forever()
"""#, portFile.path]
    child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
    try child.run()
    defer { if child.isRunning { child.terminate() }; try? FileManager.default.removeItem(at: portFile) }
    var port: String?
    for _ in 0..<100 {
        port = try? String(contentsOf: portFile, encoding: .utf8)
        if let port, let value = UInt16(port), value > 0 { break }
        port = nil
        try await Task.sleep(for: .milliseconds(20))
    }
    let number = try #require(port)
    for version in ["2025-11-25", "2026-07-28"] {
        let connection = MCPConnection(config: .init(name: "http-fixture", transport: .http, url: "http://127.0.0.1:\(number)/mcp", protocolVersion: version))
        do {
            #expect(try await connection.listTools().map(\.name) == ["echo"])
            let result = try await connection.callTool(name: "echo", arguments: .object([:]))
            #expect(result["content"]?.array?.first?["text"]?.string == "HTTP verified")
            await connection.close()
        } catch { await connection.close(); throw error }
    }
}
