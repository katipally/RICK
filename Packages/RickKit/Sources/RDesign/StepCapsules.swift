import SwiftUI

/// Progress through a short setup: one capsule per step, filled up to and including the current one. Spoken as one element, so `label` says where the person is.
public struct RickStepCapsules: View {
    private let count: Int
    private let current: Int
    private let label: LocalizedStringKey

    public init(count: Int, current: Int, label: LocalizedStringKey) {
        self.count = count
        self.current = current
        self.label = label
    }

    public var body: some View {
        HStack(spacing: RickSpacing.xs) {
            ForEach(0..<count, id: \.self) { index in
                Capsule().fill(index <= current ? Color.rickAccent : Color.rickStroke).frame(height: RickSpacing.xxs)
            }
        }
        .rickAnimation(.morph, value: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}
