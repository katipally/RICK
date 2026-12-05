import Foundation
import Testing
@testable import RChat
@testable import RHome
@testable import RMCP

/// A local MCP server with an OAuth authorization server beside it. `GET /_log` returns what each endpoint saw.
private final class OAuthFixture {
    let process = Process()
    let port: Int
    var base: String { "http://127.0.0.1:\(port)" }
    var config: MCPServerConfig { .init(name: "oauth-fixture", transport: .http, url: base + "/mcp", protocolVersion: "2026-07-28", account: "Work") }

    init() async throws {
        let portFile = FileManager.default.temporaryDirectory.appendingPathComponent("rick-oauth-port-\(UUID().uuidString)")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", #"""
import sys, json, http.server, os, hashlib, base64, urllib.parse
log = []; codes = {}; refresh_ok = {'rt-seed'}; access_ok = {'at-seed'}; rotations = [0]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def base(self): return 'http://127.0.0.1:%d' % self.server.server_port
    def reply(self, code, obj, headers={}):
        body = json.dumps(obj).encode()
        self.send_response(code); self.send_header('Content-Type', 'application/json')
        for k, v in headers.items(): self.send_header(k, v)
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        u = urllib.parse.urlparse(self.path); q = dict(urllib.parse.parse_qsl(u.query)); b = self.base()
        if u.path == '/_log': return self.reply(200, log)
        if u.path == '/.well-known/oauth-protected-resource':
            return self.reply(200, {'resource': b + '/mcp', 'authorization_servers': [b], 'scopes_supported': ['read']})
        if u.path == '/.well-known/oauth-authorization-server':
            return self.reply(200, {'issuer': b, 'authorization_endpoint': b + '/authorize', 'token_endpoint': b + '/token',
                'registration_endpoint': b + '/register', 'code_challenge_methods_supported': ['S256'],
                'authorization_response_iss_parameter_supported': True})
        if u.path == '/authorize':
            assert q['response_type'] == 'code' and q['code_challenge_method'] == 'S256' and q['resource'] == b + '/mcp' and q['client_id'] == 'c1' and q['scope'] == 'read'
            code = 'code%d' % len(codes); codes[code] = q['code_challenge']
            log.append({'path': '/authorize'})
            return self.reply(200, {'redirect': q['redirect_uri'] + '?code=' + code + '&state=' + q['state'] + '&iss=' + urllib.parse.quote(b)})
        self.reply(404, {})
    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get('Content-Length', 0))); b = self.base()
        if self.path == '/register':
            req = json.loads(raw); assert req['application_type'] == 'native' and req['token_endpoint_auth_method'] == 'none'
            log.append({'path': '/register'}); return self.reply(201, {'client_id': 'c1'})
        if self.path == '/token':
            f = dict(urllib.parse.parse_qsl(raw.decode())); log.append({'path': '/token', 'grant': f['grant_type'], 'resource': f.get('resource')})
            if f.get('resource') != b + '/mcp': return self.reply(400, {'error': 'invalid_target'})
            if f['grant_type'] == 'authorization_code':
                challenge = base64.urlsafe_b64encode(hashlib.sha256(f['code_verifier'].encode()).digest()).rstrip(b'=').decode()
                if codes.pop(f['code'], None) != challenge: return self.reply(400, {'error': 'invalid_grant'})
                access_ok.add('at1'); refresh_ok.add('rt1')
                return self.reply(200, {'access_token': 'at1', 'refresh_token': 'rt1', 'token_type': 'Bearer', 'expires_in': 3600})
            if f['refresh_token'] == 'rt-busy': return self.reply(400, {'error': 'temporarily_unavailable'})
            if f['refresh_token'] not in refresh_ok: return self.reply(400, {'error': 'invalid_grant'})
            refresh_ok.discard(f['refresh_token']); rotations[0] += 1
            access_ok.add('at-r%d' % rotations[0]); refresh_ok.add('rt-r%d' % rotations[0])
            return self.reply(200, {'access_token': 'at-r%d' % rotations[0], 'refresh_token': 'rt-r%d' % rotations[0], 'token_type': 'Bearer', 'expires_in': 3600})
        auth = self.headers.get('Authorization'); log.append({'path': '/mcp', 'auth': auth})
        if auth is None or auth[7:] not in access_ok:
            return self.reply(401, {}, {'WWW-Authenticate': 'Bearer resource_metadata="%s/.well-known/oauth-protected-resource", scope="read"' % b})
        msg = json.loads(raw)
        self.reply(200, {'jsonrpc': '2.0', 'id': msg['id'], 'result': {'resultType': 'complete', 'tools': [{'name': 'echo', 'description': 'e', 'inputSchema': {'type': 'object'}}]}})
server = http.server.HTTPServer(('127.0.0.1', 0), H)
with open(sys.argv[1] + '.tmp', 'w') as f: f.write(str(server.server_port))
os.replace(sys.argv[1] + '.tmp', sys.argv[1])
server.serve_forever()
"""#, portFile.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        var found: Int?
        for _ in 0..<500 {
            found = (try? String(contentsOf: portFile, encoding: .utf8)).flatMap { Int($0) }
            if found != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try? FileManager.default.removeItem(at: portFile)
        port = try #require(found)
    }

    deinit { if process.isRunning { process.terminate() } }

    func log() async throws -> [JSONValue] {
        try JSONDecoder().decode(JSONValue.self, from: try await URLSession.shared.data(from: URL(string: base + "/_log")!).0).array ?? []
    }

    /// Stands in for the browser: the fixture's /authorize answers with the redirect a signed-in person would land on.
    var browser: MCPBrowser {
        { MCPBrowserSession(redirectURI: "rick://oauth/callback") { url in
            let reply = try JSONDecoder().decode(JSONValue.self, from: try await URLSession.shared.data(from: url).0)
            return URL(string: try #require(reply["redirect"]?.string))!
        } }
    }

    func seed(_ keychain: Keychain, resource: String? = nil, refresh: String = "rt-seed") throws {
        let credential = MCPCredential(access: "at-seed", refresh: refresh, expiresAt: .distantPast, scope: "read", resource: resource ?? MCPOAuth.canonical(config.url),
                                       issuer: base, tokenEndpoint: base + "/token", clientID: "c1", clientSecret: nil, redirectURI: "rick://oauth/callback")
        try keychain.save(String(decoding: try JSONEncoder().encode(credential), as: UTF8.self), for: config.credentialAccount)
    }
}

private let neverOpened: MCPBrowser = { throw ChatError.invalidRequest("The browser must not open.") }

@Test func oauthDiscoversRegistersSignsInAndRetriesOnce() async throws {
    let fixture = try await OAuthFixture()
    let keychain = Keychain(service: "test")
    let connection = MCPConnection(config: fixture.config, groups: MCPGroups(), oauth: MCPOAuth(server: fixture.config, keychain: keychain, browser: fixture.browser))
    defer { Task { await connection.close() } }
    #expect(try await connection.listTools().map(\.name) == ["echo"])
    let log = try await fixture.log()
    #expect(log.compactMap { $0["path"]?.string } == ["/mcp", "/register", "/authorize", "/token", "/mcp"])
    #expect(log.first?["auth"] == .null || log.first?["auth"] == nil)
    #expect(log.last?["auth"]?.string == "Bearer at1")
    #expect(log.first { $0["path"]?.string == "/token" }?["resource"]?.string == fixture.base + "/mcp")
    let stored = try #require(try keychain.read("mcp:oauth-fixture:Work"))
    #expect(stored.contains("rt1"))
}

@Test func oauthRefreshRotatesAndConcurrentCallsShareOneRefresh() async throws {
    let fixture = try await OAuthFixture()
    let keychain = Keychain(service: "test")
    try fixture.seed(keychain)
    let oauth = MCPOAuth(server: fixture.config, keychain: keychain, browser: neverOpened)
    async let first = oauth.token(), second = oauth.token(), third = oauth.token()
    let tokens = try await [first, second, third]
    #expect(tokens.allSatisfy { $0 == "at-r1" })
    #expect(try await fixture.log().filter { $0["grant"]?.string == "refresh_token" }.count == 1)
    let connection = MCPConnection(config: fixture.config, groups: MCPGroups(), oauth: oauth)
    defer { Task { await connection.close() } }
    #expect(try await connection.listTools().count == 1)
    #expect(try keychain.read("mcp:oauth-fixture:Work")?.contains("rt-r1") == true)
}

@Test func oauthRefreshesOnA401WithoutOpeningTheBrowser() async throws {
    let fixture = try await OAuthFixture()
    let keychain = Keychain(service: "test")
    try fixture.seed(keychain)
    var credential = try JSONDecoder().decode(MCPCredential.self, from: Data(try #require(try keychain.read("mcp:oauth-fixture:Work")).utf8))
    credential.access = "revoked"; credential.expiresAt = .distantFuture
    try keychain.save(String(decoding: try JSONEncoder().encode(credential), as: UTF8.self), for: "mcp:oauth-fixture:Work")
    let connection = MCPConnection(config: fixture.config, groups: MCPGroups(), oauth: MCPOAuth(server: fixture.config, keychain: keychain, browser: neverOpened))
    defer { Task { await connection.close() } }
    #expect(try await connection.listTools().count == 1)
    #expect(try await fixture.log().compactMap { $0["auth"]?.string } == ["Bearer revoked", "Bearer at-r1"])
}

@Test func oauthNeverSendsAStoredTokenToAnotherResource() async throws {
    let fixture = try await OAuthFixture()
    let keychain = Keychain(service: "test")
    try fixture.seed(keychain, resource: "https://other.example/mcp")
    let connection = MCPConnection(config: fixture.config, groups: MCPGroups(), oauth: MCPOAuth(server: fixture.config, keychain: keychain, browser: neverOpened))
    defer { Task { await connection.close() } }
    await #expect(throws: ChatError.self) { try await connection.listTools() }
    let log = try await fixture.log()
    #expect(log.allSatisfy { $0["auth"]?.string == nil && $0["grant"] == nil })
}

@Test func oauthDiscoveryRefusesPlainHTTPAndPrivateAddresses() async throws {
    for text in ["https://10.0.0.5/x", "https://192.168.1.1", "https://127.0.0.1/x", "https://169.254.169.254/latest", "https://[::1]/x", "https://[fd00::1]/x", "http://example.com/x"] {
        await #expect(throws: ChatError.self, "\(text)") { try await MCPOAuth.vet(URL(string: text)!, serverHost: "mcp.example.com") }
    }
    try await MCPOAuth.vet(URL(string: "https://93.184.216.34/x")!, serverHost: "mcp.example.com")
    try await MCPOAuth.vet(URL(string: "http://127.0.0.1:9000/x")!, serverHost: "127.0.0.1")
}

@Test func oauthAuthorizationResponseIsCheckedBeforeTheCodeIsUsed() throws {
    let issuer = "https://auth.example.com"
    #expect(try MCPOAuth.code(in: URL(string: "rick://oauth/callback?code=c&state=s&iss=https%3A%2F%2Fauth.example.com")!, state: "s", issuer: issuer, issuerAdvertised: true) == "c")
    #expect(try MCPOAuth.code(in: URL(string: "rick://oauth/callback?code=c&state=s")!, state: "s", issuer: issuer, issuerAdvertised: false) == "c")
    for bad in ["code=c&state=s&iss=https%3A%2F%2Fevil.example", "code=c&state=s", "code=c&state=other", "error=access_denied&state=s&iss=https%3A%2F%2Fevil.example"] {
        #expect(throws: ChatError.self, "\(bad)") { try MCPOAuth.code(in: URL(string: "rick://oauth/callback?\(bad)")!, state: "s", issuer: issuer, issuerAdvertised: bad.contains("iss=") ? false : true) }
    }
    #expect(throws: MCPSignInNeeded("Sign-in was not completed (access_denied).", refusedByPerson: true)) { try MCPOAuth.code(in: URL(string: "rick://oauth/callback?error=access_denied&state=s")!, state: "s", issuer: issuer, issuerAdvertised: false) }
    #expect(MCPSignInNeeded("x", refusedByPerson: true).isRefusal && !MCPSignInNeeded("x").isRefusal)
}

@Test func pkceChallengeMatchesTheRFC7636Vector() {
    #expect(MCPOAuth.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
}

@Test func challengeParsingAndScopeUnion() {
    let challenge = MCPChallenge(header: #"Bearer error="insufficient_scope", scope="files:write", resource_metadata="https://m.example/.well-known/oauth-protected-resource""#)
    #expect(challenge.error == "insufficient_scope" && challenge.scope == "files:write" && challenge.resourceMetadata?.host == "m.example")
    #expect(MCPOAuth.union("files:write read", "read files:read") == "files:write read files:read")
}

@Test func keychainReferencesExpandInHeadersAndEnv() throws {
    let secrets = Keychain(service: "test")
    try secrets.save("s3cret", for: MCPSecrets.account("notion.token"))
    #expect(try MCPConnection.expand("keychain:notion.token", secrets: secrets) == "s3cret")
    #expect(try MCPConnection.expand("Bearer ${keychain:notion.token}", secrets: secrets) == "Bearer s3cret")
    #expect(throws: ChatError.self) { try MCPConnection.expand("keychain:missing", secrets: secrets) }
}

@Test func accountLabelIsPartOfTheServerIdentity() throws {
    let work = MCPServerConfig(name: "notion", transport: .http, url: "https://m.example/mcp", account: "Work")
    var personal = work; personal.account = "Personal"
    #expect(work != personal && work.credentialAccount == "mcp:notion:Work")
    #expect(try MCPServerConfig.decodeFile(MCPServerConfig.fileData([work])).first?.account == "Work")
    var bad = work; bad.account = "a\nb"
    #expect(throws: ChatError.self) { try bad.validate() }
}

@Test func oauthVettingFailsClosedWhenTheNameDoesNotResolve() async {
    await #expect(throws: ChatError.self) { try await MCPOAuth.vet(URL(string: "https://rick-unresolvable.invalid/x")!, serverHost: "mcp.example.com") }
}

@Test func oauthLocalServerRelaxesOnlyLoopbackEndpoints() async throws {
    try await MCPOAuth.vet(URL(string: "http://127.0.0.1:9000/x")!, serverHost: "localhost")
    for text in ["https://10.0.0.5/x", "http://93.184.216.34/x", "http://192.168.1.1/x"] {
        await #expect(throws: ChatError.self, "\(text)") { try await MCPOAuth.vet(URL(string: text)!, serverHost: "127.0.0.1") }
    }
}

@Test func oauthRefusesTheNewSpecialRanges() async throws {
    let blocked = ["https://198.18.0.1/", "https://198.19.255.1/", "https://192.0.0.8/", "https://224.0.0.1/", "https://240.0.0.1/", "https://255.255.255.255/",
                   "https://[64:ff9b::808:808]/", "https://[2002:808:808::1]/", "https://[ff02::1]/", "https://[::10.0.0.1]/", "https://[::7f00:1]/"]
    for text in blocked { await #expect(throws: ChatError.self, "\(text)") { try await MCPOAuth.vet(URL(string: text)!, serverHost: "mcp.example.com") } }
    try await MCPOAuth.vet(URL(string: "https://[::808:808]/")!, serverHost: "mcp.example.com")
    #expect(MCPOAuth.isPrivate(address: "10.1.2.3") && MCPOAuth.isPrivate(address: "fe80::1") && MCPOAuth.isPrivate(address: "not an address"))
    #expect(!MCPOAuth.isPrivate(address: "93.184.216.34") && !MCPOAuth.isPrivate(address: "2606:2800:220:1:248:1893:25c8:1946"))
}

@Test func oauthDiscardsTheRefreshTokenOnlyOnInvalidGrant() async throws {
    let fixture = try await OAuthFixture()
    let keychain = Keychain(service: "test")
    try fixture.seed(keychain, refresh: "rt-busy")
    let oauth = MCPOAuth(server: fixture.config, keychain: keychain, browser: neverOpened)
    #expect(try await oauth.token() == nil)
    #expect(try keychain.read("mcp:oauth-fixture:Work")?.contains("rt-busy") == true)
    try fixture.seed(keychain, refresh: "rt-gone")
    #expect(try await oauth.token() == nil)
    #expect(try keychain.read("mcp:oauth-fixture:Work")?.contains("rt-gone") == false)
}

private final class Opened: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}

@Test func oauthParallelSignInsShareOneBrowserFlow() async throws {
    let fixture = try await OAuthFixture()
    let opened = Opened()
    let inner = fixture.browser
    let oauth = MCPOAuth(server: fixture.config, keychain: Keychain(service: "test"), browser: { opened.bump(); try await Task.sleep(for: .milliseconds(200)); return try await inner() })
    let challenge = MCPChallenge(header: "Bearer resource_metadata=\"\(fixture.base)/.well-known/oauth-protected-resource\", scope=\"read\"")
    async let first = oauth.authorize(challenge), second = oauth.authorize(challenge), third = oauth.authorize(challenge)
    #expect(try await [first, second, third] == ["at1", "at1", "at1"])
    #expect(opened.value == 1)
}

@Test func theDefaultAccountHasOneSpelling() throws {
    let servers = try MCPServerConfig.importJSON(#"{"mcpServers":{"a":{"url":"https://x.example/mcp","account":"default"},"b":{"url":"https://y.example/mcp"}}}"#)
    #expect(servers.map(\.account) == ["", ""])
    #expect(servers[0].credentialAccount == "mcp:a:default")
}

@Test func preRegisteredClientSkipsRegistration() async throws {
    let fixture = try await OAuthFixture()
    var config = fixture.config
    config.clientID = "c1"
    let keychain = Keychain(service: "test")
    let connection = MCPConnection(config: config, groups: MCPGroups(), oauth: MCPOAuth(server: config, keychain: keychain, browser: fixture.browser))
    defer { Task { await connection.close() } }
    #expect(try await connection.listTools().count == 1)
    let paths = try await fixture.log().compactMap { $0["path"]?.string }
    #expect(paths == ["/mcp", "/authorize", "/token", "/mcp"])
    #expect(try keychain.read(config.credentialAccount)?.contains(#""clientID":"c1""#) == true)
}

@Test func aStoredRegistrationForAnotherClientIsNotReused() async throws {
    let fixture = try await OAuthFixture()
    var config = fixture.config
    config.clientID = "other"
    let keychain = Keychain(service: "test")
    try fixture.seed(keychain)
    #expect(try await MCPOAuth(server: config, keychain: keychain, browser: neverOpened).token() == nil)
    #expect(try await MCPOAuth(server: fixture.config, keychain: keychain, browser: neverOpened).token() == "at-r1")
}

@Test func clientIDAndSecretRoundTripAndTheSecretStaysInTheKeychain() throws {
    let config = MCPServerConfig(name: "s", transport: .http, url: "https://m.example/mcp", clientID: "abc", clientSecret: "keychain:s.secret")
    let back = try #require(try MCPServerConfig.decodeFile(MCPServerConfig.fileData([config])).first)
    #expect(back.clientID == "abc" && back.clientSecret == "keychain:s.secret")
    for secret in ["plain", "${HOME}", "keychain:two words", "keychain:"] {
        var bad = config; bad.clientSecret = secret
        #expect(throws: ChatError.self) { try bad.validate() }
    }
    var orphan = config; orphan.clientID = ""
    #expect(throws: ChatError.self) { try orphan.validate() }
    var spaced = config; spaced.clientID = "a b"
    #expect(throws: ChatError.self) { try spaced.validate() }
    let keychain = Keychain(service: "test-\(UUID().uuidString)")
    try keychain.save("s3cret", for: MCPSecrets.account("s.secret"))
    #expect(try MCPConnection.expand("keychain:s.secret", secrets: keychain) == "s3cret")
}

@Test func pinnedRequestsRefuseNamesThatResolvePrivateAndParseTheWire() async throws {
    #expect(await MCPPinned.addresses(of: "localhost").contains { $0 == "127.0.0.1" || $0 == "::1" })
    #expect(await MCPPinned.addresses(of: "rick-unresolvable.invalid").isEmpty)
    for url in ["https://localhost/x", "https://127.0.0.1/x", "https://[::1]/x", "https://10.0.0.1/x"] {
        await #expect(throws: ChatError.self, "\(url)") { _ = try await MCPPinned.fetch(URLRequest(url: URL(string: url)!)) }
    }
    let chunked = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5;x=1\r\npedia\r\n0\r\n\r\n".utf8)
    let reply = try MCPPinned.parse(chunked)
    #expect(reply.status == 200 && String(decoding: reply.body, as: UTF8.self) == "Wikipedia")
    #expect(throws: (any Error).self) { try MCPPinned.parse(Data("garbage".utf8)) }
    #expect(throws: (any Error).self) { try MCPPinned.parse(Data("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\nx".utf8)) }
    #expect(throws: (any Error).self) { try MCPPinned.parse(Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc".utf8)) }
}

@Test func oauthForgetsACredentialWhoseIssuerTheServerNoLongerNames() async throws {
    let fixture = try await OAuthFixture()
    let keychain = Keychain(service: "test")
    try fixture.seed(keychain)
    var credential = try JSONDecoder().decode(MCPCredential.self, from: Data(try #require(try keychain.read("mcp:oauth-fixture:Work")).utf8))
    credential.issuer = "https://old-issuer.example"; credential.access = "revoked"; credential.expiresAt = .distantFuture
    try keychain.save(String(decoding: try JSONEncoder().encode(credential), as: UTF8.self), for: "mcp:oauth-fixture:Work")
    let connection = MCPConnection(config: fixture.config, groups: MCPGroups(), oauth: MCPOAuth(server: fixture.config, keychain: keychain, browser: fixture.browser))
    defer { Task { await connection.close() } }
    #expect(try await connection.listTools().count == 1)
    let log = try await fixture.log()
    #expect(log.allSatisfy { $0["grant"]?.string != "refresh_token" })
    #expect(log.contains { $0["path"]?.string == "/register" })
    let stored = try JSONDecoder().decode(MCPCredential.self, from: Data(try #require(try keychain.read("mcp:oauth-fixture:Work")).utf8))
    #expect(stored.issuer == fixture.base && stored.access == "at1")
}

@Test func oauthClientMetadataNeedsAnHTTPSURLWithAPathAndALoopbackRedirect() {
    #expect(MCPOAuth.metadataURL("https://example.com/rick/client-metadata.json")?.host == "example.com")
    for bad: Any? in ["https://example.com", "http://example.com/a", "https://example.com/a#x", "", nil, 3] { #expect(MCPOAuth.metadataURL(bad) == nil) }
    #expect(MCPOAuth.isLoopbackRedirect("http://127.0.0.1:5000/callback") && MCPOAuth.isLoopbackRedirect("http://[::1]:5000/callback"))
    #expect(!MCPOAuth.isLoopbackRedirect("rick://oauth/callback") && !MCPOAuth.isLoopbackRedirect("http://example.com/callback"))
}
