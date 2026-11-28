import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

/// The expanded view of one of Rick's reply notifications: the last few messages of that chat, read-only. It reads them from the App Group (`ThreadPeek`), where the app left them when it posted the notification,
/// and falls back to the notification's own text. The system's buttons and Reply field sit under it, so nothing here takes input.
@objc(RickNotificationViewController)
final class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private let model = PeekModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: PeekView(model: model))
        // The view's height follows its content, which the system reads from the preferred size.
        host.sizingOptions = .preferredContentSize
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        preferredContentSize = host.preferredContentSize
    }

    func didReceive(_ notification: UNNotification) {
        let content = notification.request.content
        let thread = (content.userInfo["rick"] as? [String: Any])?["thread"] as? String ?? content.threadIdentifier
        if let snapshot = ThreadPeek.read(thread), !snapshot.lines.isEmpty {
            model.lines = snapshot.lines
        } else {
            model.lines = [ThreadPeek.Line(fromUser: false, text: content.body)]
        }
    }
}

@MainActor @Observable
private final class PeekModel {
    var lines: [ThreadPeek.Line] = []
}

private struct PeekView: View {
    let model: PeekModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(model.lines.enumerated()), id: \.offset) { _, line in
                HStack {
                    if line.fromUser { Spacer(minLength: 32) }
                    Text(line.text)
                        .font(.body)
                        .lineLimit(line.fromUser ? 3 : 8)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(line.fromUser ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .accessibilityLabel(Text(line.fromUser ? "You: \(line.text)" : "Rick: \(line.text)"))
                    if !line.fromUser { Spacer(minLength: 32) }
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
