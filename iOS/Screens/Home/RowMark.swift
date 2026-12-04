import SwiftUI
import UIKit

/// swift-chat's cells carry no message id this app can read, so each row puts an empty view of this kind in its footer.
/// The swipe to reply and the jumps through the transcript find a row's id by looking for it in the cell.
struct RowMark: UIViewRepresentable {
    let id: String
    var replyable = false

    func makeUIView(context: Context) -> Marker { Marker() }

    func updateUIView(_ view: Marker, context: Context) {
        (view.rowID, view.replyable) = (id, replyable)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Marker, context: Context) -> CGSize? { .zero }

    final class Marker: UIView {
        /// Registers the mark under its row's id, so a row's cell is found without walking every visible cell.
        var rowID = "" {
            didSet {
                guard rowID != oldValue else { return }
                if Self.live[oldValue]?.mark === self { Self.live[oldValue] = nil }
                if !rowID.isEmpty { Self.live[rowID] = Weak(mark: self) }
            }
        }
        var replyable = false

        private struct Weak { weak var mark: Marker? }
        /// The mark that draws each row id now. A cell made again for another row moves its mark to the new id. O(1) to find.
        private static var live: [String: Weak] = [:]

        /// The mark drawing row `id` at this moment, if one is.
        static func mark(for id: String) -> Marker? {
            guard let mark = live[id]?.mark, mark.rowID == id else { return nil }
            return mark
        }

        isolated deinit {
            if Self.live[rowID]?.mark === self { Self.live[rowID] = nil }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { nil }

        /// The mark inside `root`. O(subviews of the cell).
        static func find(in root: UIView) -> Marker? {
            if let mark = root as? Marker { return mark }
            for child in root.subviews {
                if let mark = find(in: child) { return mark }
            }
            return nil
        }
    }
}
