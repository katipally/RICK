import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The exact text a diagnostics report holds, shown before anything leaves the Mac. The person copies it, saves it or copies it and opens a new GitHub issue to paste it into; Rick sends nothing itself.
struct DiagnosticsReportView: View {
    let text: String
    private let lines: [Substring]
    private static let newIssue = URL(string: "https://github.com/katipally/RICK/issues/new")!
    @State private var copied = false
    @State private var issueOpened = false
    @State private var problem: String?

    init(text: String) {
        self.text = text
        lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            Text("This is the whole report, and nothing is sent until you send it. It never holds your messages, transcripts or selected text. Rick replaced keys, tokens, passwords, email addresses, your account name, the folders and file name of anything in your home folder (Rick's own files keep their names), and the credentials, query and fragment of web addresses, which keep their site and path. Your Mac's model, macOS version, app names, error text and anything else in the log are left as they are, so read it before you send.")
                .settingsFootnote()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines.indices, id: \.self) { Text(verbatim: String(lines[$0])).font(.rickMono).foregroundStyle(Color.rickTextSecondary) }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(RickSpacing.sm)
            }
            .rickCard(padding: 0, radius: RickRadius.control)
            if let problem { StatusLabel(text: "\(problem)", tone: .error) }
            if issueOpened { StatusLabel(text: "Copied. Paste it into the new issue.", tone: .success) }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                Button(copied ? LocalizedStringKey("Copied") : "Copy") { copy() }
                Button("Save…") { save() }
                Button("Copy and open issue") { openIssue() }.buttonStyle(.rick(.primary))
                    .help(Text("Copies the report, then opens a new issue on GitHub. Nothing is posted until you paste it and submit. Issues on this project are public."))
            }
        }
        .padding(RickSpacing.lg)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        AccessibilityNotification.Announcement(String(localized: "Copied")).post()
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = String(localized: "Rick diagnostics \(Date.now.formatted(.iso8601.year().month().day())).txt")
        panel.allowedContentTypes = [.plainText]
        panel.present(holding: nil) { response in
            guard response == .OK, let url = panel.url else { return }
            do { try text.write(to: url, atomically: true, encoding: .utf8); problem = nil }
            catch { problem = String(localized: "Could not save the report: \(error.localizedDescription)") }
        }
    }

    private func openIssue() {
        copy()
        if NSWorkspace.shared.open(Self.newIssue) {
            problem = nil
            issueOpened = true
        } else {
            issueOpened = false
            problem = String(localized: "Could not open GitHub. The report is copied; open \(Self.newIssue.absoluteString) yourself.")
        }
    }
}
