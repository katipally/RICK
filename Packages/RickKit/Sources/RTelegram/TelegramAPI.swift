import Foundation
import RHome

/// A tappable button under a phone message. `data` comes back when it is tapped.
public struct ChatButton: Codable, Sendable, Equatable {
    public let label: String
    public let data: String
    public init(label: String, data: String) { self.label = label; self.data = data }
}

public struct TelegramUser: Codable, Equatable, Sendable {
    public var id: Int64
    public var username: String?
    public var firstName: String?
    public var lastName: String?
    public init(id: Int64, username: String? = nil, firstName: String? = nil, lastName: String? = nil) { self.id = id; self.username = username; self.firstName = firstName; self.lastName = lastName }

    /// First and last name, without the control and direction characters a name could use to pass for someone else on the Mac.
    public var displayName: String {
        let name = [firstName, lastName].compactMap { $0 }.joined(separator: " ")
        return String(String.UnicodeScalarView(name.unicodeScalars.filter { ![Unicode.GeneralCategory.control, .format].contains($0.properties.generalCategory) }))
    }
}

public struct TelegramChat: Codable, Equatable, Sendable {
    public var id: Int64
    public var type: String
    public init(id: Int64, type: String = "private") { self.id = id; self.type = type }
}

public struct TelegramFileRef: Codable, Equatable, Sendable {
    public var fileId: String
    public var fileName: String?
    public var mimeType: String?
    public var fileSize: Int?
    public init(fileId: String, fileName: String? = nil, mimeType: String? = nil, fileSize: Int? = nil) { self.fileId = fileId; self.fileName = fileName; self.mimeType = mimeType; self.fileSize = fileSize }
}

public struct TelegramMessage: Codable, Equatable, Sendable {
    public var messageId: Int
    /// Unix seconds.
    public var date: Int
    public var from: TelegramUser?
    public var chat: TelegramChat
    public var text: String?
    public var caption: String?
    /// The same picture at several sizes, smallest first.
    public var photo: [TelegramFileRef]?
    public var voice: TelegramFileRef?
    public var document: TelegramFileRef?
    /// Set on a message the owner forwarded from someone else, whose words are not the owner's.
    public var forwardOrigin: TelegramOrigin?
    public init(messageId: Int, date: Int, from: TelegramUser?, chat: TelegramChat, text: String? = nil, caption: String? = nil, photo: [TelegramFileRef]? = nil, voice: TelegramFileRef? = nil, document: TelegramFileRef? = nil, forwardOrigin: TelegramOrigin? = nil) {
        self.messageId = messageId; self.date = date; self.from = from; self.chat = chat; self.text = text; self.caption = caption; self.photo = photo; self.voice = voice; self.document = document; self.forwardOrigin = forwardOrigin
    }
}

/// Where a forwarded message first came from (Bot API `MessageOrigin`): `user`, `hidden_user`, `chat` or `channel`.
public struct TelegramOrigin: Codable, Equatable, Sendable {
    public var type: String
    public init(type: String) { self.type = type }
}

public struct TelegramCallback: Codable, Equatable, Sendable {
    public var id: String
    public var from: TelegramUser
    public var message: TelegramMessage?
    public var data: String?
    public init(id: String, from: TelegramUser, message: TelegramMessage?, data: String?) { self.id = id; self.from = from; self.message = message; self.data = data }
}

public struct TelegramUpdate: Codable, Equatable, Sendable {
    public var updateId: Int
    public var message: TelegramMessage?
    public var callbackQuery: TelegramCallback?
    public init(updateId: Int, message: TelegramMessage? = nil, callbackQuery: TelegramCallback? = nil) { self.updateId = updateId; self.message = message; self.callbackQuery = callbackQuery }
}

public enum TelegramError: Error, Equatable, LocalizedError {
    /// Telegram refused. `retryAfter` is the flood-control wait on a 429.
    case api(code: Int, description: String, retryAfter: Int?)
    /// The request never got an answer: offline, timed out, or the connection dropped.
    case network
    case malformed

    public var errorDescription: String? {
        switch self {
        case .api(_, let description, _): "Telegram said: \(description)"
        case .network: "Could not reach Telegram."
        case .malformed: "Telegram sent something Rick could not read."
        }
    }
}

/// Sends one request and returns the body with its HTTP status. Tests supply a fake; the app uses `TelegramClient.live`.
public typealias TelegramHTTP = @Sendable (URLRequest) async throws -> (Data, Int)

/// The Bot API calls Rick makes. Errors never carry the token, which sits in every URL.
private struct Sent: Decodable { var messageId: Int }

public struct TelegramClient: Sendable {
    /// Seconds Telegram holds a `getUpdates` open when nothing arrives. The request's own timeout is longer, so the answer is never cut off by the client.
    public static let pollSeconds = 30
    private static let slack = 20.0
    /// Telegram lets a bot download files up to 20 MB.
    public static let maxDownload = 20_000_000

    private let token: String
    private let http: TelegramHTTP

    public init(token: String, http: @escaping TelegramHTTP = TelegramClient.live) { self.token = token; self.http = http }

    public static let live: TelegramHTTP = { request in
        do {
            let (data, response) = try await URLSession.telegram.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch is CancellationError { throw CancellationError() } catch let error as URLError where error.code == .cancelled { throw CancellationError() } catch { throw TelegramError.network }
    }

    private func url(_ method: String) -> URL { URL(string: "https://api.telegram.org/bot\(token)/\(method)")! }

    private struct Envelope<Result: Decodable>: Decodable {
        struct Parameters: Decodable { var retryAfter: Int? }
        var ok: Bool
        var result: Result?
        var description: String?
        var errorCode: Int?
        var parameters: Parameters?
    }

    private static let decoder: JSONDecoder = { let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase; return decoder }()

    func call<Result: Decodable>(_ method: String, _ body: [String: any Sendable] = [:], as: Result.Type = Result.self, timeout: Double = 20) async throws -> Result {
        var request = URLRequest(url: url(method), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try decode(await http(request))
    }

    private func decode<Result: Decodable>(_ reply: (Data, Int)) throws -> Result {
        let envelope: Envelope<Result>
        do { envelope = try Self.decoder.decode(Envelope<Result>.self, from: reply.0) } catch {
            if reply.1 >= 400 || reply.1 == 0 { throw TelegramError.api(code: reply.1, description: "HTTP \(reply.1)", retryAfter: nil) }
            throw TelegramError.malformed
        }
        guard envelope.ok, let result = envelope.result else {
            throw TelegramError.api(code: envelope.errorCode ?? reply.1, description: envelope.description ?? "request failed", retryAfter: envelope.parameters?.retryAfter)
        }
        return result
    }

    public func getMe() async throws -> TelegramUser { try await call("getMe") }

    /// A bot with a webhook set gets a 409 from `getUpdates`, so pairing clears it first. Pending updates are kept.
    public func deleteWebhook() async throws { _ = try await call("deleteWebhook", as: Bool.self) }

    /// Confirms every update below `offset` and waits up to `timeout` seconds for a new one.
    public func getUpdates(offset: Int?, timeout: Int = pollSeconds) async throws -> [TelegramUpdate] {
        var body: [String: any Sendable] = ["timeout": timeout, "allowed_updates": ["message", "callback_query"]]
        if let offset { body["offset"] = offset }
        return try await call("getUpdates", body, timeout: Double(timeout) + Self.slack)
    }

    /// The id of the newest waiting update, or nil when none waits. Nothing is confirmed.
    public func latestUpdateID() async throws -> Int? { try await getUpdates(offset: -1, timeout: 0).last?.updateId }

    private static func keyboard(_ buttons: [ChatButton]) -> [String: any Sendable] {
        ["inline_keyboard": [buttons.map { ["text": $0.label, "callback_data": $0.data] }]]
    }

    /// Plain text, no parse mode: markup that fails to parse is a refused message, and plain text cannot fail that way. Returns the new message's id.
    @discardableResult
    public func sendMessage(chat: Int64, text: String, buttons: [ChatButton] = []) async throws -> Int {
        var body: [String: any Sendable] = ["chat_id": chat, "text": text, "disable_web_page_preview": true]
        if !buttons.isEmpty { body["reply_markup"] = Self.keyboard(buttons) }
        return try await call("sendMessage", body, as: Sent.self).messageId
    }

    /// Replaces a message's text and takes its buttons away.
    public func editMessage(chat: Int64, id: Int, text: String) async throws {
        _ = try await call("editMessageText", ["chat_id": chat, "message_id": id, "text": text, "disable_web_page_preview": true], as: Bool.self)
    }

    public func answerCallback(_ id: String, text: String? = nil) async throws {
        _ = try await call("answerCallbackQuery", text.map { ["callback_query_id": id, "text": $0] } ?? ["callback_query_id": id], as: Bool.self)
    }

    /// Shows "typing" for about 5 seconds.
    public func typing(chat: Int64) async throws { _ = try await call("sendChatAction", ["chat_id": chat, "action": "typing"], as: Bool.self) }

    public func download(_ file: TelegramFileRef) async throws -> Data {
        if let size = file.fileSize, size > Self.maxDownload { throw TelegramError.api(code: 400, description: "file is too big", retryAfter: nil) }
        struct Located: Decodable { var filePath: String? }
        guard let path = try await call("getFile", ["file_id": file.fileId], as: Located.self).filePath, let url = URL(string: "https://api.telegram.org/file/bot\(token)/\(path)") else { throw TelegramError.malformed }
        let (data, status) = try await http(URLRequest(url: url, timeoutInterval: 60))
        guard status == 200, data.count <= Self.maxDownload else { throw TelegramError.api(code: status, description: "download failed", retryAfter: nil) }
        return data
    }

    public func sendPhoto(chat: Int64, data: Data, mediaType: String) async throws {
        let boundary = "rick-" + UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) { body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)) }
        field("chat_id", String(chat))
        let ext = mediaType.split(separator: "/").last.map(String.init) ?? "png"
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"image.\(ext)\"\r\nContent-Type: \(mediaType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: url("sendPhoto"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        _ = try decode(await http(request)) as Sent
    }
}

extension URLSession {
    /// No cache and no cookies: nothing of a bot conversation is kept by the URL loading system.
    static let telegram = URLSession(configuration: { let c = URLSessionConfiguration.ephemeral; c.waitsForConnectivity = false; return c }())
}
