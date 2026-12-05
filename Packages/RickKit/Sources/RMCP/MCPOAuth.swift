import CryptoKit
import Foundation
import Network
import RChat
import RHome
import Darwin
import os

/// What a 401 or 403 asked for, from `WWW-Authenticate` (RFC 6750, RFC 9728).
struct MCPChallenge: Equatable, Sendable {
    var resourceMetadata: URL?
    var scope: String?
    var error: String?

    init(header: String?) {
        let text = header ?? ""
        var found: [String: String] = [:]
        for match in Self.parameter.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let key = Range(match.range(at: 1), in: text), let value = Range(match.range(at: 2), in: text) else { continue }
            found[text[key].lowercased()] = String(text[value])
        }
        resourceMetadata = found["resource_metadata"].flatMap(URL.init(string:)); scope = found["scope"]; error = found["error"]
    }
    private static let parameter = NSRegularExpression.constant(#"([A-Za-z_]+)="([^"]*)""#)
}

/// The server asked for authorization and the person has not completed the sign-in that grants it.
public struct MCPSignInNeeded: LocalizedError, PersonRefusal, Equatable {
    public let reason: String
    public let refusedByPerson: Bool
    public init(_ reason: String, refusedByPerson: Bool = false) { (self.reason, self.refusedByPerson) = (reason, refusedByPerson) }
    public var errorDescription: String? { reason }
}

/// One browser round trip: the redirect URI to register, then the sign-in page's final redirect.
public struct MCPBrowserSession: Sendable {
    public let redirectURI: String
    public let authorize: @Sendable (URL) async throws -> URL
    public let end: @Sendable () -> Void
    public init(redirectURI: String, authorize: @escaping @Sendable (URL) async throws -> URL, end: @escaping @Sendable () -> Void = {}) {
        self.redirectURI = redirectURI; self.authorize = authorize; self.end = end
    }
}
public typealias MCPBrowser = @Sendable () async throws -> MCPBrowserSession

/// What one server and account keep in the Keychain. The client registration travels with the tokens because it belongs to one issuer.
struct MCPCredential: Codable, Equatable, Sendable {
    var access: String
    var refresh: String?
    var expiresAt: Date?
    var scope: String
    var resource: String
    var issuer: String
    var tokenEndpoint: String
    var clientID: String
    var clientSecret: String?
    var redirectURI: String
}

/// Concurrent refreshes of one (server, account) share one request, so a rotating refresh token is spent once.
private actor MCPRefreshGate {
    static let shared = MCPRefreshGate()
    private var running: [String: Task<MCPCredential?, Error>] = [:]
    func run(_ key: String, _ work: @escaping @Sendable () async throws -> MCPCredential?) async throws -> MCPCredential? {
        if let task = running[key] { return try await task.value }
        let task = Task { try await work() }
        running[key] = task
        defer { running[key] = nil }
        return try await task.value
    }
}

private final class MCPNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

/// The address a request actually connected to, so a hostname that resolved publicly at vetting and privately at connection is caught.
private final class MCPPeer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let seen = OSAllocatedUnfairLock<(address: String?, proxied: Bool)>(initialState: (nil, false))
    var address: String? { seen.withLock { $0.address } }
    var proxied: Bool { seen.withLock { $0.proxied } }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let last = metrics.transactionMetrics.last
        seen.withLock { $0 = (last?.remoteAddress, last?.isProxyConnection ?? false) }
    }
}

/// OAuth 2.1 for one MCP server entry, following the MCP authorization spec: RFC 9728 and 8414 discovery, PKCE S256,
/// RFC 8707 `resource`, RFC 9207 `iss`, and a client that is pre-registered, else from a Client ID Metadata Document, else Dynamic Client Registration.
public actor MCPOAuth {
    public static let keychain = Keychain(service: "com.katipally.rick.mcp")
    /// An HTTPS URL of a hosted client metadata document, from the `RickMCPClientMetadataURL` Info.plist key. When set and the authorization server supports it, it is the client_id.
    public static let clientMetadataURL = metadataURL(Bundle.main.object(forInfoDictionaryKey: "RickMCPClientMetadataURL"))

    private let server: MCPServerConfig
    private let store: Keychain
    private let browser: MCPBrowser
    private let network: URLSession
    private let resource: String
    private let account: String
    private let clientMetadata: URL?

    public init(server: MCPServerConfig, keychain: Keychain = MCPOAuth.keychain, clientMetadata: URL? = MCPOAuth.clientMetadataURL, browser: @escaping MCPBrowser = MCPLoopback.session) {
        self.server = server; store = keychain; self.browser = browser; self.clientMetadata = clientMetadata
        resource = Self.canonical(server.url); account = server.credentialAccount
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 30; settings.httpShouldSetCookies = false; settings.urlCache = nil
        network = URLSession(configuration: settings, delegate: MCPNoRedirect(), delegateQueue: nil)
    }

    // MARK: Tokens

    /// The stored access token for this server's resource, refreshed first when it is about to expire. Nil when signed out.
    func token() async throws -> String? {
        guard let credential = load() else { return nil }
        if let expiry = credential.expiresAt, expiry.timeIntervalSinceNow < 60 { return try await renew(rejected: nil) ?? nil }
        return credential.access
    }

    /// Trades the refresh token for a new access token. `rejected` is the token the server just refused, so a caller that
    /// lost the race to another refresh picks up the new token instead of spending the refresh token twice.
    /// With the `challenge` that came with the rejection, a stored credential whose issuer the server no longer names is forgotten, not refreshed.
    func renew(rejected: String?, challenge: MCPChallenge? = nil) async throws -> String? {
        guard let stored = load() else { return nil }
        if let challenge, let issuers = try? await protectedResource(challenge)["authorization_servers"]?.array?.compactMap(\.string), !issuers.contains(stored.issuer) {
            signOut(); return nil
        }
        guard stored.refresh != nil else { return nil }
        return try await MCPRefreshGate.shared.run(account + " " + resource) { [self] in
            guard let current = await load(), current.refresh != nil else { return nil }
            if let rejected, current.access != rejected { return current }
            return try await exchangeRefresh(current)
        }?.access
    }

    public nonisolated func signOut() { try? store.delete(account) }

    private func load() -> MCPCredential? {
        guard let text = try? store.read(account), let credential = try? JSONDecoder().decode(MCPCredential.self, from: Data(text.utf8)),
              credential.resource == resource, server.clientID.isEmpty || credential.clientID == server.clientID else { return nil }
        return credential
    }

    private func save(_ credential: MCPCredential) throws {
        try store.save(String(decoding: try JSONEncoder().encode(credential), as: UTF8.self), for: account)
    }

    private func exchangeRefresh(_ current: MCPCredential) async throws -> MCPCredential? {
        guard let refresh = current.refresh, let endpoint = URL(string: current.tokenEndpoint) else { return nil }
        try await Self.vet(endpoint, serverHost: serverHost)
        var fields = ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": current.clientID, "resource": resource]
        if let secret = current.clientSecret { fields["client_secret"] = secret }
        let (data, status) = try await post(endpoint, form: fields)
        guard status == 200, let reply = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            if status == 400 || status == 401, (try? JSONDecoder().decode(JSONValue.self, from: data))?["error"]?.string == "invalid_grant" { var spent = current; spent.refresh = nil; try save(spent) }
            return nil
        }
        guard let next = Self.credential(from: reply, replacing: current) else { return nil }
        try save(next)
        return next
    }

    // MARK: Sign-in

    /// Discovery, registration and the browser step. Returns the new access token.
    func authorize(_ challenge: MCPChallenge) async throws -> String {
        guard let credential = try await MCPRefreshGate.shared.run("authorize " + account + " " + resource, { [self] in try await signIn(challenge) }) else {
            throw MCPSignInNeeded("Sign-in did not complete.")
        }
        return credential.access
    }

    private func signIn(_ challenge: MCPChallenge) async throws -> MCPCredential {
        let metadata = try await protectedResource(challenge)
        let issuer = try await selectIssuer(metadata)
        let issuerMetadata = try await authorizationServer(issuer)
        guard let authorizationEndpoint = issuerMetadata["authorization_endpoint"]?.string.flatMap(URL.init(string:)),
              let tokenEndpoint = issuerMetadata["token_endpoint"]?.string.flatMap(URL.init(string:)) else {
            throw ChatError.invalidRequest("The authorization server did not publish its endpoints.")
        }
        guard issuerMetadata["code_challenge_methods_supported"]?.array?.contains(.string("S256")) == true else {
            throw ChatError.invalidRequest("This authorization server does not support PKCE S256, so Rick will not sign in.")
        }
        try await Self.vet(authorizationEndpoint, serverHost: serverHost); try await Self.vet(tokenEndpoint, serverHost: serverHost)

        let hosted = hostedClient(issuerMetadata)
        let session = try await browserSession(loopback: hosted != nil || !server.clientID.isEmpty)
        defer { session.end() }
        let previous = load().flatMap { $0.issuer == issuer ? $0 : nil }
        let client = try await registeredClient(issuerMetadata, hosted: hosted, redirectURI: session.redirectURI, previous: previous)

        let scope = Self.union(challenge.scope ?? metadata["scopes_supported"]?.array?.compactMap(\.string).joined(separator: " "), previous?.scope)
        let verifier = Self.random(32), state = Self.random(16)
        var query = [("response_type", "code"), ("client_id", client.id), ("redirect_uri", session.redirectURI),
                     ("code_challenge", Self.challenge(for: verifier)), ("code_challenge_method", "S256"), ("state", state), ("resource", resource)]
        if !scope.isEmpty { query.append(("scope", scope)) }
        var url = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false)
        url?.percentEncodedQuery = Self.form(query)
        guard let authorizeURL = url?.url else { throw ChatError.invalidRequest("The authorization endpoint is not a usable address.") }

        let callback = try await session.authorize(authorizeURL)
        let code = try Self.code(in: callback, state: state, issuer: issuer,
                                 issuerAdvertised: issuerMetadata["authorization_response_iss_parameter_supported"] == .bool(true))
        var fields = ["grant_type": "authorization_code", "code": code, "redirect_uri": session.redirectURI,
                      "client_id": client.id, "code_verifier": verifier, "resource": resource]
        if let secret = client.secret { fields["client_secret"] = secret }
        let (data, status) = try await post(tokenEndpoint, form: fields)
        let base = MCPCredential(access: "", refresh: nil, expiresAt: nil, scope: scope, resource: resource, issuer: issuer,
                                 tokenEndpoint: tokenEndpoint.absoluteString, clientID: client.id, clientSecret: client.secret, redirectURI: session.redirectURI)
        guard status == 200, let reply = try? JSONDecoder().decode(JSONValue.self, from: data), let credential = Self.credential(from: reply, replacing: base) else {
            throw ChatError.invalidRequest("The authorization server refused the sign-in code.")
        }
        try save(credential)
        return credential
    }

    private var serverHost: String { URL(string: server.url)?.host ?? "" }

    private func protectedResource(_ challenge: MCPChallenge) async throws -> JSONValue {
        guard let base = URL(string: resource), let host = base.host else { throw ChatError.invalidRequest("Invalid MCP URL.") }
        var candidates = challenge.resourceMetadata.map { [$0] } ?? []
        let path = base.path == "/" ? "" : base.path
        for suffix in path.isEmpty ? [""] : [path, ""] {
            var parts = URLComponents(); parts.scheme = base.scheme; parts.host = host; parts.port = base.port
            parts.path = "/.well-known/oauth-protected-resource" + suffix
            parts.url.map { candidates.append($0) }
        }
        for candidate in candidates {
            guard let metadata = try await getJSON(candidate), metadata["resource"]?.string.map(Self.canonical) == resource,
                  metadata["authorization_servers"]?.array?.isEmpty == false else { continue }
            return metadata
        }
        throw ChatError.invalidRequest("This MCP server did not publish OAuth metadata for its address.")
    }

    private func selectIssuer(_ metadata: JSONValue) async throws -> String {
        for issuer in metadata["authorization_servers"]?.array?.compactMap(\.string) ?? [] {
            if let url = URL(string: issuer), (try? await Self.vet(url, serverHost: serverHost)) != nil { return issuer }
        }
        throw ChatError.invalidRequest("No authorization server the MCP server named is safe to contact.")
    }

    private func authorizationServer(_ issuer: String) async throws -> JSONValue {
        guard let url = URL(string: issuer), let host = url.host else { throw ChatError.invalidRequest("Invalid authorization server.") }
        let path = url.path == "/" ? "" : url.path
        var origin = URLComponents(); origin.scheme = url.scheme; origin.host = host; origin.port = url.port
        let root = origin.string ?? ""
        let candidates = path.isEmpty
            ? [root + "/.well-known/oauth-authorization-server", root + "/.well-known/openid-configuration"]
            : [root + "/.well-known/oauth-authorization-server" + path, root + "/.well-known/openid-configuration" + path, root + path + "/.well-known/openid-configuration"]
        for candidate in candidates {
            // The document must name the issuer it was fetched for, or a hostile server could vouch for another.
            if let url = URL(string: candidate), let metadata = try await getJSON(url), metadata["issuer"]?.string == issuer { return metadata }
        }
        throw ChatError.invalidRequest("The authorization server's metadata could not be found.")
    }

    /// The hosted document, when no pre-registered client is set and the authorization server accepts one.
    private func hostedClient(_ metadata: JSONValue) -> URL? {
        server.clientID.isEmpty && metadata["client_id_metadata_document_supported"] == .bool(true) ? clientMetadata : nil
    }

    /// A hosted document lists only loopback redirects, and Google's Desktop clients accept only those, so a window that returns to a custom scheme gives way to the loopback listener.
    private func browserSession(loopback: Bool) async throws -> MCPBrowserSession {
        let session = try await browser()
        guard loopback, !Self.isLoopbackRedirect(session.redirectURI) else { return session }
        session.end()
        return try await MCPLoopback.session()
    }

    private func registeredClient(_ metadata: JSONValue, hosted: URL?, redirectURI: String, previous: MCPCredential?) async throws -> (id: String, secret: String?) {
        if !server.clientID.isEmpty { return (server.clientID, server.clientSecret.isEmpty ? nil : try MCPConnection.expand(server.clientSecret)) }
        if let hosted { return (hosted.absoluteString, nil) }
        if let previous, previous.redirectURI == redirectURI { return (previous.clientID, previous.clientSecret) }
        guard let endpoint = metadata["registration_endpoint"]?.string.flatMap(URL.init(string:)) else {
            throw ChatError.invalidRequest("This authorization server offers no way to register Rick as a client.")
        }
        try await Self.vet(endpoint, serverHost: serverHost)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(JSONValue.object([
            "client_name": .string("Rick"), "redirect_uris": .array([.string(redirectURI)]),
            "grant_types": .array([.string("authorization_code"), .string("refresh_token")]), "response_types": .array([.string("code")]),
            "token_endpoint_auth_method": .string("none"), "application_type": .string("native")]))
        let (data, status) = try await send(request)
        guard status == 200 || status == 201,
              let reply = try? JSONDecoder().decode(JSONValue.self, from: data), let id = reply["client_id"]?.string else {
            throw ChatError.invalidRequest("The authorization server refused to register Rick.")
        }
        return (id, reply["client_secret"]?.string)
    }

    private func getJSON(_ url: URL) async throws -> JSONValue? {
        try await Self.vet(url, serverHost: serverHost)
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, status) = try? await send(request), status == 200, data.count <= 262_144 else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    private func post(_ url: URL, form fields: [String: String]) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"; request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.form(fields.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }).utf8)
        return try await send(request)
    }

    /// A local server's own loopback endpoints and a system proxy go through URLSession, where the address connected to is checked once the response is back.
    /// Everything else resolves the name once, vets every address, and opens the connection to one of those addresses, so a name that changes its answer is never reached.
    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        let host = request.url?.host ?? ""
        let local = Self.isLoopback(serverHost) && Self.isLoopback(host)
        if !local, !MCPPinned.proxied {
            let reply = try await MCPPinned.fetch(request)
            return (reply.body, reply.status)
        }
        let peer = MCPPeer()
        let (data, response) = try await network.data(for: request, delegate: peer)
        guard local || peer.proxied || peer.address.map({ !Self.isPrivate(address: $0) }) == true else {
            throw ChatError.invalidRequest("Rick will not contact a private or local address during sign-in.")
        }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    // MARK: Pure pieces

    static func canonical(_ text: String) -> String {
        guard var parts = URLComponents(string: text) else { return text }
        parts.fragment = nil; parts.query = nil; parts.scheme = parts.scheme?.lowercased(); parts.host = parts.host?.lowercased()
        if parts.path == "/" { parts.path = "" }
        return parts.string ?? text
    }

    static func random(_ bytes: Int) -> String {
        Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max) }).base64URL
    }

    static func challenge(for verifier: String) -> String { Data(SHA256.hash(data: Data(verifier.utf8))).base64URL }

    static func union(_ first: String?, _ second: String?) -> String {
        var seen = Set<String>()
        return ((first ?? "") + " " + (second ?? "")).split(separator: " ").map(String.init).filter { seen.insert($0).inserted }.joined(separator: " ")
    }

    static func form(_ pairs: [(String, String)]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return pairs.map { "\($0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
    }

    /// RFC 9207 section 2.4 as the MCP spec tabulates it, then the state check, before the code goes anywhere.
    static func code(in callback: URL, state: String, issuer: String, issuerAdvertised: Bool) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let iss = value("iss") { guard iss == issuer else { throw ChatError.invalidRequest("The sign-in response came from a different authorization server, so Rick ignored it.") } }
        else if issuerAdvertised { throw ChatError.invalidRequest("The sign-in response did not name its authorization server, so Rick ignored it.") }
        guard value("state") == state else { throw ChatError.invalidRequest("The sign-in response did not match this request.") }
        if let error = value("error") { throw MCPSignInNeeded("Sign-in was not completed (\(error.prefix(40))).", refusedByPerson: true) }
        guard let code = value("code"), !code.isEmpty else { throw ChatError.invalidRequest("The sign-in response had no code.") }
        return code
    }

    static func credential(from reply: JSONValue, replacing base: MCPCredential) -> MCPCredential? {
        guard let access = reply["access_token"]?.string, !access.isEmpty, reply["token_type"]?.string?.lowercased() == "bearer" else { return nil }
        var next = base
        next.access = access
        next.refresh = reply["refresh_token"]?.string ?? base.refresh
        next.expiresAt = reply["expires_in"].flatMap { if case .number(let seconds) = $0 { Date(timeIntervalSinceNow: seconds) } else { nil } }
        if let scope = reply["scope"]?.string { next.scope = scope }
        return next
    }

    static func isLoopbackRedirect(_ redirectURI: String) -> Bool {
        guard let url = URL(string: redirectURI), url.scheme == "http" else { return false }
        return isLoopback(url.host ?? "")
    }

    /// A usable client metadata URL: HTTPS, with a path, and no fragment.
    static func metadataURL(_ value: Any?) -> URL? {
        guard let text = value as? String, let url = URL(string: text), url.scheme == "https", url.host != nil, url.path.count > 1, url.fragment == nil else { return nil }
        return url
    }

    static func isLoopback(_ host: String) -> Bool { ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased()) }

    /// Discovery and endpoints must be HTTPS and must not point into the local network. A local MCP server relaxes that only for endpoints that are themselves loopback.
    static func vet(_ url: URL, serverHost: String) async throws {
        let local = isLoopback(serverHost) && isLoopback(url.host ?? "")
        guard let host = url.host, url.user == nil, url.fragment == nil, url.scheme == "https" || (local && url.scheme == "http") else {
            throw ChatError.invalidRequest("Rick only contacts HTTPS addresses during sign-in.")
        }
        if !local, await reachesPrivateNetwork(host) { throw ChatError.invalidRequest("Rick will not contact a private or local address during sign-in.") }
    }

    private static func reachesPrivateNetwork(_ host: String) async -> Bool {
        await Task.detached {
            var hints = addrinfo(); hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), nil, &hints, &list) == 0, let first = list else { return true }
            defer { freeaddrinfo(first) }
            var node: UnsafeMutablePointer<addrinfo>? = first
            while let entry = node?.pointee {
                if let address = entry.ai_addr {
                    if entry.ai_family == AF_INET {
                        let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                        if isPrivate(ip) { return true }
                    } else if entry.ai_family == AF_INET6 {
                        let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
                        if isPrivate(bytes) { return true }
                    }
                }
                node = entry.ai_next
            }
            return false
        }.value
    }

    /// A numeric peer address as `URLSessionTaskTransactionMetrics.remoteAddress` prints it. Anything unparseable counts as private.
    static func isPrivate(address: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, address, &v4) == 1 { return isPrivate(UInt32(bigEndian: v4.s_addr)) }
        if inet_pton(AF_INET6, address, &v6) == 1 { return isPrivate(withUnsafeBytes(of: v6) { Array($0) }) }
        return true
    }

    static func isPrivate(_ ip: UInt32) -> Bool {
        let a = ip >> 24, b = (ip >> 16) & 255, c = (ip >> 8) & 255
        return a == 0 || a == 10 || a == 127 || a >= 224 || (a == 169 && b == 254) || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 100 && (64...127).contains(b))
            || (a == 198 && (b == 18 || b == 19)) || (a == 192 && b == 0 && c == 0)
    }

    static func isPrivate(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return true }
        if bytes[..<12].allSatisfy({ $0 == 0 }) { return isPrivate(bytes[12...].reduce(0) { $0 << 8 | UInt32($1) }) }
        if bytes[..<4] == [0x00, 0x64, 0xFF, 0x9B], bytes[4..<12].allSatisfy({ $0 == 0 }) { return true }
        if bytes[0] == 0x20 && bytes[1] == 0x02 || bytes[0] == 0xFF { return true }
        if bytes[..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            return isPrivate(bytes[12...].reduce(0) { $0 << 8 | UInt32($1) })
        }
        return bytes[..<15].allSatisfy { $0 == 0 } && bytes[15] <= 1 || bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)
    }
}

private extension Data {
    var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
}

/// Sign-in for a process with no window: a listener on 127.0.0.1 and the default browser. Used by the `rick` CLI and the engine.
public enum MCPLoopback {
    public static func session() async throws -> MCPBrowserSession {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (callbacks, sink) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (ready, readySink) = AsyncStream<UInt16?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: readySink.yield(listener.port?.rawValue)
            case .failed, .cancelled: readySink.yield(nil)
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let line = String(decoding: data ?? Data(), as: UTF8.self).prefix(while: { $0 != "\r" && $0 != "\n" }).split(separator: " ")
                let target = line.count >= 2 ? String(line[1]) : ""
                let hit = target.hasPrefix("/callback")
                if hit, let port = listener.port?.rawValue, let url = URL(string: "http://127.0.0.1:\(port)\(target)") { sink.yield(url) }
                let body = hit ? "<html><body style=\"font-family:-apple-system\"><p>Signed in. You can close this tab and return to Rick.</p></body></html>" : ""
                let head = "HTTP/1.1 \(hit ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        var bound: UInt16?
        for await port in ready { bound = port; break }
        guard let port = bound else { listener.cancel(); throw ChatError.invalidRequest("Rick could not open a local port for sign-in.") }
        return MCPBrowserSession(redirectURI: "http://127.0.0.1:\(port)/callback", authorize: { url in
            let opener = Process()
            opener.executableURL = URL(fileURLWithPath: "/usr/bin/open"); opener.arguments = [url.absoluteString]
            try opener.run()
            return try await withThrowingTaskGroup(of: URL.self) { group in
                group.addTask { for await url in callbacks { return url }; throw CancellationError() }
                group.addTask { try await Task.sleep(for: .seconds(300)); throw MCPSignInNeeded("Sign-in timed out.") }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        }, end: { listener.cancel() })
    }
}
