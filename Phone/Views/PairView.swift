import SwiftUI

struct PairView: View {
    let model: PhoneModel
    @State private var code = ""
    @State private var pairing = false
    @State private var failure: String?
    @ScaledMetric private var column = 560

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pair your Mac").font(.largeTitle.bold())
                    Text("Run rick pair in Terminal on your Mac, then scan the code it shows.").foregroundStyle(.secondary)
                }
                QRScanner { scanned in pair(scanned) }
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(alignment: .center) { if pairing { ProgressView().controlSize(.large).padding().background(.regularMaterial, in: .rect(cornerRadius: 12)) } }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Or paste the code").font(.headline)
                    TextField("rick://pair/…", text: $code, axis: .vertical)
                        .lineLimit(1...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .padding(12)
                        .background(.quaternary, in: .rect(cornerRadius: 12))
                    Button("Pair") { pair(code) }
                        .buttonStyle(.borderedProminent)
                        .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pairing)
                }
                if let failure { Text(failure).foregroundStyle(.red).accessibilityLabel("Pairing failed. \(failure)") }
            }
            .frame(maxWidth: column, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding()
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func pair(_ text: String) {
        guard !pairing else { return }
        pairing = true; failure = nil
        Task {
            do { try await model.pair(with: text) } catch { failure = PhoneModel.describe(error) }
            pairing = false
        }
    }
}
