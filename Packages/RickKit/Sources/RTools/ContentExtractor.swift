import Darwin
import Foundation
import RHome

/// The words inside a file, with where they sit. `limit` everywhere is in UTF-8 bytes, which is also what bounds the read.
public struct ExtractedText: Sendable, Equatable, Codable {
    /// A page, slide or sheet starting at `offset` (UTF-8 bytes into `text`).
    public struct Location: Sendable, Equatable, Codable {
        public var label: String
        public var offset: Int
        public init(label: String, offset: Int) { self.label = label; self.offset = offset }
    }

    public var text: String
    public var title: String?
    /// Empty for text with no parts; chunks then carry line ranges instead.
    public var locations: [Location]
    /// The file held more than `text` does.
    public var truncated: Bool

    public init(text: String, title: String? = nil, locations: [Location] = [], truncated: Bool = false) {
        self.text = text; self.title = title; self.locations = locations; self.truncated = truncated
    }
}

/// Reads a file's text. Plain text, code, HTML and the XML-in-a-zip Office formats are read in this process; PDF and the Cocoa text formats run in a child (`rick extract`)
/// that is killed when it hangs or grows past a gigabyte, since Apple's PDF text code is known to run away on some files.
public enum ContentExtractor {
    /// Raised whenever extraction or chunking changes what a file yields, so indexed files are read again.
    public static let version = 1
    public static let textLimit = 2_000_000
    public static let documentLimit = 200_000
    static let maxPages = 80
    static let textFileCap: Int64 = 8 << 20
    static let codeFileCap: Int64 = 1 << 20
    static let documentFileCap: Int64 = 100 << 20
    public static let helperTimeout = Duration.seconds(30)

    public enum Kind: Sendable { case text, code, html, office, pdf, rich }

    /// `skipped` is a decision about the file and holds until it changes; `failed` is what went wrong this time; `unavailable` is a missing helper, which a later run may have.
    public enum Failure: Error, Equatable, Sendable {
        case skipped(String), failed(String), unavailable(String)
    }

    static let kinds: [String: Kind] = {
        var kinds: [String: Kind] = [:]
        for (kind, extensions) in [
            (Kind.text, "txt md markdown mdx rst org csv tsv json jsonl yaml yml toml ini cfg conf log tex bib srt vtt xml"),
            (.code, "swift m mm h hpp c cc cpp cs java kt go rs py rb js jsx ts tsx php sh zsh bash sql lua pl r scala dart css scss vue svelte"),
            (.html, "html htm xhtml"), (.office, "docx xlsx pptx ods odp"), (.pdf, "pdf"), (.rich, "doc rtf odt"),
        ] { for name in extensions.split(separator: " ") { kinds[String(name)] = kind } }
        return kinds
    }()

    static let lockfiles: Set<String> = ["package-lock.json", "yarn.lock", "pnpm-lock.yaml", "npm-shrinkwrap.json", "package.resolved", "go.sum", "composer.lock", "cargo.lock", "gemfile.lock", "podfile.lock", "poetry.lock", "pipfile.lock", "bun.lockb"]

    public static func kind(of name: String) -> Kind? { kinds[(name as NSString).pathExtension.lowercased()] }

    private static let credentialNames: Set<String> = ["credentials", "credentials.json", "secrets.yml", "secrets.yaml", "secrets.json", "auth.json",
                                                        ".npmrc", ".pypirc", ".netrc", ".git-credentials", "htpasswd", ".htpasswd"]
    private static let credentialPrefixes = [".env", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519"]
    private static let credentialSuffixes = [".pem", ".key", ".p12", ".pfx", ".kdbx", ".secret", ".mobileprovision", ".ovpn"]

    /// What a file shows beyond `SecretGuard`'s key shapes: a bare Slack or GitHub token prefix, or a service account's `private_key` field. Compiled once.
    private static let secretShapes = try! NSRegularExpression(pattern: #"\bxox[baprs]-|github_pat_|"private_key"\s*:"#)

    /// Credentials, lockfiles and minified bundles, by name alone; O(1).
    public static func skipReason(forName name: String) -> String? {
        let name = name.lowercased()
        let jsonCredential = name.hasSuffix(".json") && (name.hasPrefix("client_secret") || name.hasPrefix("token") || name.contains("service-account"))
        if credentialNames.contains(name) || jsonCredential || name.contains(".keychain")
            || credentialPrefixes.contains(where: name.hasPrefix) || credentialSuffixes.contains(where: name.hasSuffix) { return "credentials" }
        if lockfiles.contains(name) || name.hasSuffix(".lock") { return "lockfile" }
        if [".min.js", ".min.css", "-min.js", ".bundle.js"].contains(where: name.hasSuffix) { return "minified" }
        return nil
    }

    /// A private key block anywhere in `text`, or a known key shape in its first 8 KB. O(text) for the block, O(8 KB) for the shapes.
    public static func containsSecret(_ text: String) -> Bool {
        if text.contains("PRIVATE KEY-----") { return true }
        let head = String(decoding: text.utf8.prefix(8192), as: UTF8.self)
        return SecretGuard.containsKeyShape(head) || secretShapes.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)) != nil
    }

    /// The bundled `rick`, or nil outside the app (a test run, a command line build).
    public static let bundledHelper: URL? = {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rick")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }()

    /// `inProcess` reads PDF and Cocoa text formats here instead of in the child, for tests and callers that accept the risk.
    public static func extract(_ url: URL, limit: Int = textLimit, helper: URL? = bundledHelper, inProcess: Bool = false, timeout: Duration = helperTimeout, runner: any ProcessRunning = LiveProcessRunner()) async throws -> ExtractedText {
        guard let kind = kind(of: url.lastPathComponent), kind == .pdf || kind == .rich, !inProcess else { return try extractInProcess(url, limit: limit) }
        try precheck(url, kind)
        guard let helper else { throw Failure.unavailable("the rick helper is not bundled") }
        let cap = min(limit, documentLimit)
        let result = try await runner.run(ProcessSpec(helper.path, ["extract", url.path, "--limit", String(cap)], timeout: timeout, maxBytes: cap * 6 + 4096))
        if result.timedOut { throw Failure.failed("took more than \(timeout.components.seconds) seconds") }
        if result.status == ExtractWatchdog.exitCode { throw Failure.failed("needed too much memory") }
        guard let reply = try? JSONDecoder().decode(ExtractHelper.Reply.self, from: Data(result.output.utf8)) else { throw Failure.failed("the helper stopped (\(result.status))") }
        if let text = reply.text { return text }
        throw reply.skipped == true ? Failure.skipped(reply.error ?? "skipped") : Failure.failed(reply.error ?? "unreadable")
    }

    /// Every kind, in this process. O(bytes read); the read is bounded by `limit`.
    public static func extractInProcess(_ url: URL, limit: Int = textLimit) throws -> ExtractedText {
        if let why = skipReason(forName: url.lastPathComponent) { throw Failure.skipped(why) }
        guard let kind = kind(of: url.lastPathComponent) else { throw Failure.skipped("unsupported type") }
        let size = try precheck(url, kind)
        let text = try withoutMaterializing {
            switch kind {
            case .text, .code: try plain(url, size: size, limit: min(limit, textLimit), markdown: ["md", "markdown", "mdx"].contains(url.pathExtension.lowercased()))
            case .html: try html(url, size: size, limit: min(limit, textLimit))
            case .office: try OfficeText.extract(url, type: url.pathExtension.lowercased(), limit: min(limit, documentLimit))
            case .pdf: try pdf(url, limit: min(limit, documentLimit))
            case .rich: try rich(url, type: url.pathExtension.lowercased(), limit: min(limit, documentLimit))
            }
        }
        if kind == .code, isMinified(text.text) { throw Failure.skipped("minified") }
        if containsSecret(text.text) { throw Failure.skipped("credentials") }
        return text
    }

    /// Name rules, then the file itself: a placeholder is left alone (reading it would download it) and size caps hold. Returns the size.
    @discardableResult
    static func precheck(_ url: URL, _ kind: Kind) throws -> Int64 {
        if let why = skipReason(forName: url.lastPathComponent) { throw Failure.skipped(why) }
        guard let stat = FileStat.lstat(url.path), !stat.isDirectory else { throw Failure.failed("not a readable file") }
        guard !stat.isDataless else { throw Failure.skipped("not downloaded") }
        let cap = kind == .code ? codeFileCap : [.pdf, .office, .rich].contains(kind) ? documentFileCap : textFileCap
        guard stat.size <= cap else { throw Failure.skipped("over \(cap >> 20) MB") }
        return stat.size
    }

    /// Reads on this thread with the system told not to download placeholders, and puts the thread's policy back. A read that would download fails instead.
    static func withoutMaterializing<T>(_ body: () throws -> T) rethrows -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, scope = IOPOL_SCOPE_THREAD
        let before = getiopolicy_np(type, scope)
        setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(type, scope, max(before, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)) }
        return try body()
    }

    // MARK: - Text

    private static func plain(_ url: URL, size: Int64, limit: Int, markdown: Bool) throws -> ExtractedText {
        let (text, truncated) = try readText(url, size: size, limit: limit)
        let title = markdown ? text.prefix(2000).split(separator: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) } : nil
        return ExtractedText(text: text, title: title, truncated: truncated)
    }

    private static func html(_ url: URL, size: Int64, limit: Int) throws -> ExtractedText {
        let (raw, truncated) = try readText(url, size: size, limit: limit)
        let title = raw.firstMatch(of: /(?is)<title[^>]*>(.*?)<\/title\s*>/).map { plainText(fromHTML: String($0.1)) }
        return ExtractedText(text: plainText(fromHTML: raw), title: title?.isEmpty == false ? title : nil, truncated: truncated)
    }

    /// A NUL in the first 8 KB means binary, unless a UTF-16 byte order mark says otherwise. Anything that is not UTF-8 reads as Latin-1, which accepts every byte.
    private static func readText(_ url: URL, size: Int64, limit: Int) throws -> (String, Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw Failure.failed("can't open") }
        defer { try? handle.close() }
        guard let whole = try? handle.read(upToCount: limit) else { throw Failure.failed("can't read") }
        let truncated = Int64(whole.count) < size
        let utf16 = whole.starts(with: [0xFF, 0xFE]) || whole.starts(with: [0xFE, 0xFF])
        if !utf16, whole.prefix(8192).contains(0) { throw Failure.skipped("not text") }
        if utf16, let text = String(data: whole, encoding: .utf16) { return (text, truncated) }
        // A read cut inside a character leaves up to 3 stray bytes at the end.
        var data = whole
        for _ in 0..<(truncated ? 4 : 1) {
            if let text = String(data: data, encoding: .utf8) { return (text, truncated) }
            data.removeLast(min(1, data.count))
        }
        return (String(data: whole, encoding: .isoLatin1) ?? "", truncated)
    }

    /// Few lines that are very long: a bundle a program wrote. O(n).
    private static func isMinified(_ text: String) -> Bool {
        var lines = 0, longest = 0, run = 0
        for byte in text.utf8 {
            if byte == 0x0A { lines += 1; longest = max(longest, run); run = 0 } else { run += 1 }
        }
        longest = max(longest, run)
        return longest > 3000 && text.utf8.count / max(lines + 1, 1) > 300
    }

    /// Drops scripts, styles, comments and the head; turns block ends into line breaks, strips the other tags and decodes the usual entities.
    static func plainText(fromHTML html: String) -> String {
        var text = html
        for pattern in [#"(?is)<script\b.*?</script\s*>"#, #"(?is)<style\b.*?</style\s*>"#, #"(?s)<!--.*?-->"#, #"(?is)<head\b.*?</head\s*>"#] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"(?i)<(br|/p|/div|/li|/h[1-6]|/tr|/section|/article)\b[^>]*>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        let entities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&mdash;": "-", "&ndash;": "-", "&hellip;": "..."]
        for (entity, character) in entities { text = text.replacingOccurrences(of: entity, with: character) }
        return decodeNumericEntities(text).replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\n\s*"#, with: "\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeNumericEntities(_ text: String) -> String {
        guard text.contains("&#") else { return text }
        let pattern = try! NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|[0-9]+);")
        var result = "", last = text.startIndex
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), let codeRange = Range(match.range(at: 1), in: text) else { continue }
            let code = text[codeRange]
            let value = code.hasPrefix("x") ? UInt32(code.dropFirst(), radix: 16) : UInt32(code)
            result += text[last..<range.lowerBound]
            result += value.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? " "
            last = range.upperBound
        }
        return result + text[last...]
    }
}
