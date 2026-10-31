import FoundationModels

@Generable public struct TextEntryArguments: Sendable {
    @Guide(description: "Observed running app bundleID") public var bundleID: String
    @Guide(description: "Exact editable-field label, not a ref") public var target: String
    @Guide(description: "Exact authorized single-line text; insert only") public var text: String
}

/// A narrower action interface for small models which cannot reliably carry AX refs
/// between calls. Target discovery stays in the host and ambiguity always refuses.
public struct TextEntryTool: Tool {
    public let name = "type_text"
    public let description = "Insert single-line text into an exactly labeled field; host resolves refs. Consent required. No submit/replacement/launch. Ambiguous, credential and control-character inputs refuse."
    private let session: ComputerUseSession
    public init(session: ComputerUseSession) { self.session = session }
    public func call(arguments: TextEntryArguments) async throws -> String {
        try await session.enterText(arguments)
    }
}
