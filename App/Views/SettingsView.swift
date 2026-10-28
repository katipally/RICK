import AppKit
import RChat
import SwiftUI

struct SettingsView: View {
    @Bindable var core: RickCore
    @State private var instructions = ""
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Text("Rick Settings").font(.rickTitle)
                    Spacer()
                    Text("macOS 27+").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
                VStack(alignment: .leading, spacing: 12) {
                    RickSectionHeader(title: "Apple Intelligence", actionTitle: "Check again") { core.refreshModelStatus() }
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "apple.intelligence").font(.system(size: 22)).foregroundStyle(Color.rickAccent)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(core.modelName).font(.rickRow)
                            Text(core.modelStatus.title).font(.rickCaption)
                                .foregroundStyle(core.modelStatus.isAvailable ? Color.rickSuccess : Color.rickWarning)
                            Text(core.modelStatus.detail).font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                            if core.modelStatus.isAvailable {
                                Text(core.supportsImages ? "Native image input supported" : "Text input supported; image input unavailable")
                                    .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                            }
                            if let size = core.contextSize {
                                Text("Context window: \(size.formatted()) tokens").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                            }
                        }
                        Spacer(minLength: 0)
                    }.padding(14).background(RoundedRectangle(cornerRadius: 12).fill(Color.rickSurface))
                    if !core.modelStatus.isAvailable {
                        Button("Open Apple Intelligence Settings") { openAppleIntelligenceSettings() }
                    }
                    Text("AI inference runs on this Mac. Rick has no cloud model, API key, or provider account.")
                        .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
                if let error { Text(error).font(.rickCaption).foregroundStyle(Color.rickError).textSelection(.enabled) }
                VStack(alignment: .leading, spacing: 12) {
                    RickSectionHeader(title: "Chat preferences")
                    Picker("New conversation after", selection: Binding(get: { core.sessionGapMinutes }, set: { value in
                        perform { try await core.setSessionGap(value) }
                    })) {
                        ForEach([5, 15, 30, 60, 240], id: \.self) { Text("\($0) minutes of inactivity").tag($0) }
                    }
                    Picker("Reply token budget", selection: Binding(get: { core.maxReplyTokens }, set: { value in
                        perform { try await core.setReplyTokens(value) }
                    })) {
                        ForEach([128, 256, 512, 1024, 2048], id: \.self) { Text("\($0)").tag($0) }
                    }
                    Text("The reply budget is capped to fit Apple’s context window. Long chats use recent turns; the full conversation remains in History.")
                        .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                    Text("Custom instructions").font(.rickRow)
                    TextEditor(text: $instructions).font(.rickBody).frame(height: 90)
                        .scrollContentBackground(.hidden).padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.rickSurface))
                    HStack {
                        Text("Applied to new messages.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                        Spacer()
                        Button("Save instructions") { perform { try await core.setInstructions(instructions) } }
                            .disabled(instructions == core.customInstructions)
                    }
                    Text("Rick · 0.2.0").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).padding(.top, 8)
                }.font(.rickBody)
            }.padding(.vertical, 12)
        }
        .task {
            instructions = core.customInstructions
            while !Task.isCancelled {
                core.refreshModelStatus()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        Task { do { try await operation(); error = nil } catch { self.error = error.localizedDescription } }
    }
}

func openAppleIntelligenceSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") {
        NSWorkspace.shared.open(url)
    }
}
