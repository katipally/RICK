import CoreGraphics

/// The header capsule's avatar and the mark inside it, in points at the default text size. Both scale with Dynamic Type.
/// The avatar matches the header's glass buttons, so they share one top edge and one center, and the Rick button in the header draws the same mark size.
enum StatusCapsuleSize {
    static let avatar: CGFloat = 44
    static let mark: CGFloat = 30
}
