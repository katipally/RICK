import FluidAudio
import Foundation
import Observation
import RHome

/// The downloaded Phonon 31M voice (Gradium, Apache-2.0), Rick's only voice. It is fetched once, when voice is on, and lives in one folder Rick can delete whole.
@MainActor @Observable
final class NeuralVoiceModel {
    enum State: Equatable { case missing, downloading(Double), installed, failed(String) }

    nonisolated static let variant = PocketTtsSmallModel.phonon31m
    nonisolated static let voice = "en_us_Zoey"
    /// Size of the files Rick keeps, as listed on Hugging Face.
    nonisolated static let downloadBytes: Int64 = 175_000_000

    let folder: URL
    private(set) var state = State.missing
    @ObservationIgnored var onRemove: (() -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(folder: URL) {
        self.folder = folder
        if isInstalled { state = .installed }
    }

    var pack: URL {
        folder.appendingPathComponent(PocketTtsConstants.defaultModelsSubdirectory, isDirectory: true)
            .appendingPathComponent(Repo.pocketTts.folderName, isDirectory: true)
            .appendingPathComponent(Self.variant.repoSubdirectory, isDirectory: true)
    }

    /// Reads the disk, so a half-finished download or a hand-deleted file never counts as installed.
    var isInstalled: Bool {
        ["arch.json", "pocket_state.json", "pocket_state.mlmodelc/model.mil", "mimi_decoder.mlmodelc/model.mil",
         "constants_bin/tokenizer.model", "constants_bin/text_embed_table.bin", "constants_bin/\(Self.voice).safetensors"]
            .allSatisfy { FileManager.default.fileExists(atPath: pack.appendingPathComponent($0).path) }
    }

    func download() {
        guard task == nil else { return }
        let parent = folder.deletingLastPathComponent()
        let free = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        guard free.map({ $0 > Self.downloadBytes * 2 }) ?? true else {
            state = .failed(String(localized: "There is not enough free disk space for the voice. Free some space, then try again."))
            return
        }
        state = .downloading(0)
        task = Task { [weak self, folder] in
            defer { self?.task = nil }
            do {
                _ = try await PocketTtsSmallDownloader.ensurePack(Self.variant, directory: folder) { [weak self] progress in
                    let fraction = progress.fractionCompleted
                    Task { @MainActor in self?.advance(fraction) }
                }
                if let self { state = isInstalled ? .installed : .failed(String(localized: "The voice download did not finish. Try again.")) }
            } catch {
                self?.state = Task.isCancelled ? .missing : .failed(String(localized: "The voice download failed (\(error.localizedDescription)). Nothing was installed. Try again."))
            }
        }
    }

    func cancel() { task?.cancel() }

    /// The files are there but the model would not load. `download()` checks them again, so it is also the retry.
    func loadFailed(_ error: any Error) {
        guard state == .installed else { return }
        state = .failed(String(localized: "The voice could not start (\(error.localizedDescription)). Replies show as text until it does."))
    }

    func remove() {
        task?.cancel()
        onRemove?()
        try? FileManager.default.removeItem(at: folder)
        state = .missing
    }

    private func advance(_ fraction: Double) {
        guard case .downloading = state else { return }
        state = .downloading(min(max(fraction, 0), 1))
    }
}
