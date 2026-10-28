import AppKit
import RChat

/// Asks in a floating alert so approval stays reachable when the notch closes.
struct AlertApprovalPresenter: ApprovalPresenter {
    @MainActor func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        let alert = NSAlert()
        alert.messageText = "Allow \(request.tool) \(request.action)?"
        alert.informativeText = request.summary
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Allow once")
        if request.canRemember { alert.addButton(withTitle: "Always allow") }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 1),
                             styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Rick · Approval"
        panel.level = .floating
        panel.center()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .deny); return }
                panel.makeKeyAndOrderFront(nil)
                alert.beginSheetModal(for: panel) { response in
                    panel.orderOut(nil)
                    let decision: ApprovalDecision = switch response {
                    case .alertSecondButtonReturn: .allowOnce
                    case .alertThirdButtonReturn: .alwaysAllow
                    default: .deny
                    }
                    continuation.resume(returning: decision)
                }
            }
        } onCancel: {
            Task { @MainActor in
                if let sheet = panel.attachedSheet { panel.endSheet(sheet, returnCode: .abort) }
                panel.orderOut(nil)
            }
        }
    }
}
