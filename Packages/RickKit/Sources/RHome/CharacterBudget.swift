extension String {
    /// Most UTF-8 bytes one character may take in text that is stored. A flag or a family emoji takes 25 and real text far fewer, but a character is any run of combining marks,
    /// so a limit counted in characters alone lets a few of them hide megabytes.
    public static let bytesPerCharacter = 32

    /// Whether this is at most `limit` characters and its bytes stay within the budget those characters allow. O(limit) once the byte count passes.
    public func fits(characters limit: Int) -> Bool { utf8.count <= limit * Self.bytesPerCharacter && count <= limit }

    /// The first `limit` characters, or fewer when they would pass the byte budget. O(limit).
    public func clipped(characters limit: Int) -> String {
        var kept = "", bytes = 0, characters = 0
        for character in self {
            characters += 1; bytes += character.utf8.count
            if characters > limit || bytes > limit * Self.bytesPerCharacter { break }
            kept.append(character)
        }
        return kept
    }
}
