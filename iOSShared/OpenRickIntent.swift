import AppIntents

enum RickPlace: String, AppEnum {
    case newChat

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Place in Rick")
    static let caseDisplayRepresentations: [RickPlace: DisplayRepresentation] = [.newChat: "New chat"]
}

/// Opens Rick at a place, from a control. A control opens the app through an `OpenIntent`; the Home Screen widget uses plain `rick://` links instead.
struct OpenRickIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Rick"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Place") var target: RickPlace

    init() {}

    init(_ target: RickPlace) { self.target = target }

    @MainActor func perform() async throws -> some IntentResult {
        #if !RICK_WIDGET
        switch target {
        case .newChat: RickRuntime.shared.open(.newChat)
        }
        #endif
        return .result()
    }
}
