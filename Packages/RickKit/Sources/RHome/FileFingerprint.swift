import Foundation

public enum FileFingerprint {
    /// Size and modification time, or `missing`. Reads the file's attributes only, never its content.
    public static func of(_ path: String) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return "missing" }
        return "\((attributes[.size] as? NSNumber)?.int64Value ?? 0):\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }
}
