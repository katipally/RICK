import Foundation
import RHome

public struct ModelProviderInfo: Sendable, Equatable {
    public var name: String
    /// Whether Settings holds what the provider needs: a saved key, or an address for a server that takes none. The key itself never leaves the Keychain.
    public var configured: Bool
    public var consented: Bool

    public init(name: String, configured: Bool, consented: Bool) {
        self.name = name; self.configured = configured; self.consented = consented
    }
}

/// What a model-facing text must name for `models`, so the app can say whether it means something.
public enum ModelField: Sendable {
    case selection, effort, provider
}

/// Something Rick can reach out to that the person can switch on or off.
public struct Connection: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable { case mcp, skill, source, app }
    public var kind: Kind
    public var name: String
    public var enabled: Bool
    public var detail: String

    public init(kind: Kind, name: String, enabled: Bool, detail: String = "") {
        self.kind = kind; self.name = name; self.enabled = enabled; self.detail = detail
    }
}

/// How `settings`, `models` and `connections` reach the running app. RTools cannot see the app's core, so it supplies this, and every write goes through the setter the Settings screen uses.
public protocol SelfControlling: Sendable {
    func settings() async -> RickSettings
    /// Yields each time any setting changes, from any writer, so a card showing one reads it again at once instead of on a timer.
    func settingChanges() async -> AsyncStream<Void>
    /// Writes one key by its `route`, so a change has the same side effects as one made in Settings. Throws with a plain reason when the app refuses it.
    func apply(_ spec: SettingSpec, _ value: SettingValue) async throws
    func providers() async -> [ModelProviderInfo]
    /// `text` in the spelling Settings stores, or nil when it names nothing.
    func canonical(_ field: ModelField, _ text: String) -> String?
    func connections() async -> [Connection]
    func setConnection(_ kind: Connection.Kind, _ name: String, enabled: Bool) async throws
}
