import RHome
import Foundation
import os
import RChat

/// The models of each provider that can draw, read once per provider and kept for the life of the process.
public final class ImageModelList: Sendable {
    public static let shared = ImageModelList()
    private let lists = OSAllocatedUnfairLock(initialState: [ImageProvider: [String]]())
    private static let pageLimit = 10
    public init() {}

    /// The provider's own list of image models, sorted, or its built-in names when it cannot be read: offline, no consent, no key, or a failed request.
    /// A failure is not remembered. Apple's names come from the device. O(n log n) in the number of models the provider lists.
    public func models(for provider: ImageProvider, consent: ConsentLedger, keychain: Keychain = CloudProvider.keychain, session: URLSession = .shared,
                       online: (@Sendable () -> Bool)? = nil, refresh: Bool = false) async -> [String] {
        if !refresh, let known = lists.withLock({ $0[provider] }) { return known }
        let found: [String]?
        if let cloud = provider.cloud {
            guard (online ?? { Reachability.shared.isOnline })(), consent.granted(cloud), let key = try? keychain.read(cloud.rawValue), !key.isEmpty else { return provider.models }
            found = try? await fetch(provider, cloud, transport: CloudTransport(session: session) { key })
        } else {
            found = await AppleImageGenerator.styles()
        }
        guard let found, !found.isEmpty else { return provider.models }
        lists.withLock { $0[provider] = found }
        return found
    }

    private func fetch(_ provider: ImageProvider, _ cloud: CloudProvider, transport: CloudTransport) async throws -> [String] {
        var found = Set<String>()
        var token: String?
        for _ in 0..<Self.pageLimit {
            var url = provider == .google ? cloud.defaultBaseURL!.appending(components: "v1beta", "models") : cloud.defaultBaseURL!.appending(components: "models")
            if provider == .openrouter { url.append(queryItems: [URLQueryItem(name: "output_modalities", value: "image")]) }
            if provider == .google { url.append(queryItems: [URLQueryItem(name: "pageSize", value: "1000")] + (token.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])) }
            let page = try await ImageHTTP.send(url, body: nil, timeout: 15, provider: cloud, transport: transport)
            found.formUnion(Self.imageModels(provider, page))
            token = provider == .google ? (page["nextPageToken"] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
            if token == nil { break }
        }
        return found.sorted { ($0.lowercased(), $0) < ($1.lowercased(), $1) }
    }

    /// Google names its drawing models "...-image" or "...nano-banana..."; Imagen answers `predict`, not `generateContent`, so it is not listed.
    static func imageModels(_ provider: ImageProvider, _ page: [String: Any]) -> [String] {
        switch provider {
        case .google:
            return (page["models"] as? [[String: Any]] ?? []).compactMap { entry in
                guard (entry["supportedGenerationMethods"] as? [String])?.contains("generateContent") == true, var name = entry["name"] as? String else { return nil }
                if name.hasPrefix("models/") { name.removeFirst(7) }
                return name.contains("image") || name.contains("nano-banana") ? name : nil
            }
        case .openai:
            return (page["data"] as? [[String: Any]] ?? []).compactMap { entry in
                guard let id = entry["id"] as? String, id.contains("gpt-image") || id.hasPrefix("dall-e") else { return nil }
                return id
            }
        case .openrouter:
            return (page["data"] as? [[String: Any]] ?? []).compactMap { entry in
                guard let id = entry["id"] as? String, ((entry["architecture"] as? [String: Any])?["output_modalities"] as? [String])?.contains("image") == true else { return nil }
                return id
            }
        case .apple:
            return []
        }
    }
}
