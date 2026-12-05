import Foundation

/// When Sentinel checks where Rick sends requests. `background` covers tasks and watch runs nobody sits at, `all` also covers chat, `off` checks nothing.
public enum SentinelMode: String, Codable, Sendable, CaseIterable { case background, all, off }

public enum SentinelVerdict: Sendable, Equatable { case allow, block, ask }

/// The person's domain lists. An entry covers its domain and every subdomain; the most specific entry wins, and a block beats an allow of equal length.
public struct SentinelPolicy: Sendable, Equatable {
    public var mode = SentinelMode.background
    public var allow: [String] = []
    public var block: [String] = []

    public init(mode: SentinelMode = .background, allow: [String] = [], block: [String] = []) { self.mode = mode; self.allow = allow; self.block = block }

    /// Whether a request from `caller` is checked at all. A caller is background when nobody sits at the chat it came from:
    /// tasks, watch runs, sub-agents, programs calling over MCP, and any run started unattended (`rick run --unattended`).
    public func applies(caller: String, unattended: Bool) -> Bool {
        switch mode {
        case .off: false
        case .all: true
        case .background: unattended || ["task", "watch", "subagent", "external"].contains(caller)
        }
    }

    /// O(entries).
    public func verdict(for host: String) -> SentinelVerdict {
        func best(_ list: [String]) -> Int { list.filter { Sentinel.covers($0, host) }.map(\.count).max() ?? -1 }
        let (allowed, blocked) = (best(allow), best(block))
        return blocked < 0 && allowed < 0 ? .ask : blocked >= allowed ? .block : .allow
    }
}

/// Reading destinations out of what a tool was asked to reach.
public enum Sentinel {
    /// The destination of the call being approved, set around an approval that was asked with a plain message, such as an MCP call.
    @TaskLocal public static var destination: String?

    /// The host of an address or a bare host name, lowercased. Nil for this Mac and its network, which the tools judge on their own.
    public static func host(of destination: String) -> String? {
        let text = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var host = URL(string: text.contains("://") ? text : "https://" + text)?.host(percentEncoded: false)?.lowercased() else { return nil }
        if host.hasPrefix("[") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        return host.isEmpty || isLocal(host) ? nil : host
    }

    /// This Mac or its network: `localhost`, a local-only name, or an address literal that is loopback, private or link-local. A name that merely looks like an address (`127.attacker.com`) is a public name.
    private static func isLocal(_ host: String) -> Bool {
        if host == "localhost" || [".local", ".localhost", ".internal", ".lan", ".home", ".localdomain"].contains(where: host.hasSuffix) { return true }
        if let bytes = ipv4(host) { return isLocalAddress(bytes) }
        var address = in6_addr()
        guard inet_pton(AF_INET6, String(host.prefix { $0 != "%" }), &address) == 1 else { return false }
        let b = withUnsafeBytes(of: address) { Array($0) }
        if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff { return isLocalAddress(Array(b[12...])) }
        return (b[0..<15].allSatisfy { $0 == 0 } && b[15] <= 1) || b[0] & 0xfe == 0xfc || (b[0] == 0xfe && b[1] & 0xc0 == 0x80)
    }

    private static func isLocalAddress(_ b: [UInt8]) -> Bool {
        b[0] == 0 || b[0] == 10 || b[0] == 127 || (b[0] == 100 && (64...127).contains(b[1])) || (b[0] == 169 && b[1] == 254) || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
    }

    /// The four bytes of a dotted-quad address, or nil for anything else.
    private static func ipv4(_ text: String) -> [UInt8]? {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1 ? withUnsafeBytes(of: address) { Array($0) } : nil
    }

    /// A list entry as typed: a domain, an address with a path, or `*.domain`. Nil when nothing usable is left.
    public static func normalize(_ entry: String) -> String? {
        var text = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        text = String(text.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        if let colon = text.lastIndex(of: ":"), text[text.index(after: colon)...].allSatisfy(\.isNumber) { text = String(text[..<colon]) }
        while text.hasPrefix("*") || text.hasPrefix(".") { text.removeFirst() }
        while text.hasSuffix(".") { text.removeLast() }
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }) else { return nil }
        return text
    }

    /// Whether `entry` (already normalized) is `host` or a parent domain of it.
    public static func covers(_ entry: String, _ host: String) -> Bool { host == entry || host.hasSuffix("." + entry) }

    private static let fileExtensions: Set<String> = ["txt", "json", "jsonl", "html", "htm", "csv", "tsv", "log", "zip", "gz", "bz2", "xz", "tar", "tgz", "sh", "py", "js", "ts", "tsx", "jsx", "go", "rs", "rb", "md", "pdf",
                                                      "png", "jpg", "jpeg", "gif", "svg", "webp", "xml", "yml", "yaml", "toml", "ini", "cfg", "out", "bin", "dmg", "pkg", "tmp", "bak", "conf", "swift", "plist",
                                                      "sql", "db", "pem", "crt", "key", "env", "docx", "xlsx", "pptx", "mp3", "mp4", "mov", "wav", "iso", "lock"]

    /// The hosts a shell command plainly reaches: every `scheme://` address (`s3://` reaches AWS), and for network commands (`curl`, `wget`, `nc`, `ssh`, `scp`, `rsync`...)
    /// a bare host, `user@host` or `host:path` argument that is an IPv4 address or ends in a letters-only top-level domain that is not a file extension.
    /// Commands that reach the network without saying so (a script, `git`) are not caught here; the command's own approval card still shows them. O(command length).
    public static func destinations(inShell command: String) -> [String] {
        var found: [String] = []
        func add(_ text: String) { if let host = host(of: text), !found.contains(host) { found.append(host) } }
        for match in command.matches(of: /[A-Za-z][A-Za-z0-9+.-]*:\/\/[^\s'"`<>|;&()\\]+/) {
            let address = String(match.output)
            add(address.lowercased().hasPrefix("s3:") ? "s3.amazonaws.com" : address)
        }
        guard command.contains(/\b(?:curl|wget|nc|ncat|netcat|telnet|ssh|scp|sftp|rsync|ftp)\b/) else { return found }
        for word in command.split(whereSeparator: \.isWhitespace) {
            var token = word.trimmingCharacters(in: CharacterSet(charactersIn: "'\"`;|&()"))
            if token.hasPrefix("--"), let equals = token.firstIndex(of: "=") { token = String(token[token.index(after: equals)...]) }
            guard !token.hasPrefix("-"), !token.contains("://") else { continue }
            if let at = token.lastIndex(of: "@") { token = String(token[token.index(after: at)...]) }
            let name = String(token.prefix { $0 != "/" && $0 != ":" && $0 != "?" })
            guard name.contains(/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/), let last = name.split(separator: ".").last else { continue }
            let tld = last.lowercased()
            if ipv4(name) != nil || (tld.count >= 2 && (tld.allSatisfy(\.isLetter) || tld.hasPrefix("xn--")) && !fileExtensions.contains(tld)) { add(name) }
        }
        return found
    }
}
