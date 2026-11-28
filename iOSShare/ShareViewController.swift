import SwiftUI
import UIKit

/// The share sheet's entry point. It hosts the SwiftUI compose view and hands the items the system gives it to the model.
@objc(RickShareViewController)
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareView(model: model) { [weak self] sent in self?.close(sent: sent) })
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem])?.flatMap { $0.attachments ?? [] } ?? []
        Task { await model.load(providers) }
    }

    private func close(sent: Bool) {
        if sent { extensionContext?.completeRequest(returningItems: nil) } else {
            model.discard()
            extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        }
    }
}
