import SwiftUI

public extension View {
    /// A short confirmation such as "Copied" or "Saved": it rises from the bottom edge, holds for `RickTiming.copiedHold` and leaves. Set the message to show it.
    func rickToast(_ message: Binding<String?>) -> some View { modifier(RickToastModifier(message: message)) }
}

private struct RickToastModifier: ViewModifier {
    @Binding var message: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let message {
                    Text(message)
                        .font(.rickCaptionMedium)
                        .foregroundStyle(Color.rickTextPrimary)
                        .padding(.horizontal, RickSpacing.lg)
                        .padding(.vertical, RickSpacing.sm)
                        .background(Color.rickSurface, in: Capsule())
                        .padding(.bottom, RickSpacing.xl)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                        .allowsHitTesting(false)
                }
            }
            .rickAnimation(.success, value: message)
            .onChange(of: message) { _, new in if let new { AccessibilityNotification.Announcement(new).post() } }
            .task(id: message) {
                guard message != nil, (try? await Task.sleep(for: .seconds(RickTiming.copiedHold))) != nil else { return }
                message = nil
            }
    }
}

/// What a load shows when it failed: the reason and one action, in place of a spinner that never ends.
public struct RickErrorRow: View {
    private let message: String
    private let action: LocalizedStringKey
    private let retry: () -> Void

    public init(_ message: String, action: LocalizedStringKey = "Retry", retry: @escaping () -> Void) {
        self.message = message
        self.action = action
        self.retry = retry
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.rickWarning)
                .accessibilityHidden(true)
            Text(message)
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button(action, action: retry)
                .buttonStyle(.rick(.ghost, size: .bare))
                .font(.rickCaptionMedium)
                .foregroundStyle(Color.rickTextPrimary)
        }
        .padding(.horizontal, RickSpacing.md)
        .padding(.vertical, RickSpacing.sm)
        .background(RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous).fill(Color.rickWarning.opacity(RickOpacity.wash)))
    }
}

/// A spinner for a load that can fail. It turns into the error row when `failure` is set, or when the load is still going after `RickTiming.loadPatience`.
public struct RickLoading: View {
    private let failure: String?
    private let slow: String
    private let action: LocalizedStringKey
    private let retry: () -> Void
    @State private var late = false

    public init(failure: String? = nil, slow: String, action: LocalizedStringKey = "Retry", retry: @escaping () -> Void) {
        self.failure = failure
        self.slow = slow
        self.action = action
        self.retry = retry
    }

    public var body: some View {
        if failure != nil || late {
            RickErrorRow(failure ?? slow, action: action) {
                late = false
                retry()
            }
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .task {
                    guard (try? await Task.sleep(for: .seconds(RickTiming.loadPatience))) != nil else { return }
                    late = true
                }
        }
    }
}
