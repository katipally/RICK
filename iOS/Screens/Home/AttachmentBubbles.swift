import QuickLook
import RDesign
import RStore
import RSync
import SwiftUI

/// The photos and files a message carries. Photos draw as one collage, each file as its own bubble.
struct RowMedia: View {
    let media: [ChatRow.Media]
    let alignment: HorizontalAlignment

    private struct File {
        let name: String
        let file: String
        let bytes: Int64?
    }

    var body: some View {
        let photos = media.compactMap { (item: ChatRow.Media) -> PhotoCollage.Photo? in
            switch item.source {
            case .image(let file, let width, let height): PhotoCollage.Photo(file: file, width: width, height: height)
            case .file: nil
            }
        }
        let files = media.compactMap { (item: ChatRow.Media) -> File? in
            switch item.source {
            case .file(let name, let file, let bytes): File(name: name, file: file, bytes: bytes)
            case .image: nil
            }
        }
        VStack(alignment: alignment, spacing: RickSpacing.xs) {
            if !photos.isEmpty { PhotoCollage(photos: photos) }
            ForEach(Array(files.enumerated()), id: \.offset) { FileBubble(name: $0.element.name, file: $0.element.file, bytes: $0.element.bytes) }
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
    }
}

/// Up to four pictures, two to a row, with a count on the last when more were sent. A tap opens the picture in Quick Look, downloading it first if it is in iCloud.
struct PhotoCollage: View {
    struct Photo: Equatable {
        let file: String
        let width: Int?
        let height: Int?
    }

    let photos: [Photo]

    @Environment(\.attachmentStore) private var store
    @Environment(\.attachmentFetcher) private var fetcher
    @State private var opening: String?
    @State private var preview: URL?

    private static let visible = 4
    private static let widthShare = 0.62
    private static let pairRatio = 0.8
    private static let singleRatios = 0.75...1.5
    private static let unknownRatio = 4.0 / 3.0

    var body: some View {
        let shown = Array(photos.prefix(Self.visible))
        Grid(horizontalSpacing: RickSpacing.hair, verticalSpacing: RickSpacing.hair) {
            if shown.count == 1 {
                GridRow { cell(shown, at: 0, ratio: Self.ratio(of: shown[0])) }
            } else {
                ForEach(Array(stride(from: 0, to: shown.count, by: 2)), id: \.self) { start in
                    GridRow {
                        cell(shown, at: start, ratio: Self.pairRatio)
                        if start + 1 < shown.count { cell(shown, at: start + 1, ratio: Self.pairRatio) }
                    }
                }
            }
        }
        .containerRelativeFrame(.horizontal) { width, _ in width * Self.widthShare }
        .clipShape(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
        .trackedQuickLook($preview)
    }

    private static func ratio(of photo: Photo) -> Double {
        guard let width = photo.width, let height = photo.height, width > 0, height > 0 else { return unknownRatio }
        return min(max(Double(width) / Double(height), singleRatios.lowerBound), singleRatios.upperBound)
    }

    private func cell(_ shown: [Photo], at index: Int, ratio: Double) -> some View {
        let photo = shown[index]
        let hidden = index == shown.count - 1 ? photos.count - shown.count : 0
        return Button { open(photo.file) } label: {
            ThumbnailView(file: photo.file)
                .aspectRatio(ratio, contentMode: .fit)
                .overlay {
                    if opening == photo.file {
                        ProgressView()
                    } else if hidden > 0 {
                        ZStack {
                            Color.rickScrim
                            Text(verbatim: "+\(hidden)").font(.rickTitle).foregroundStyle(Color.rickOnAccent)
                        }
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Photo \(index + 1) of \(photos.count)"))
        .accessibilityHint(Text("Opens the photo"))
    }

    private func open(_ file: String) {
        guard opening == nil else { return }
        opening = file
        Task {
            defer { opening = nil }
            if let fetcher { preview = try? await fetcher.ensure(file: file, progress: nil) } else { preview = store?.directory.appendingPathComponent(file) }
        }
    }
}

/// A file as a bubble: name, type and size, and the one control that fits where it is. In iCloud it shows a download button, mid-download a ring that stops it,
/// and once on this phone a tap opens it in Quick Look. The file goes to disk and is never read into memory.
struct FileBubble: View {
    let name: String
    let file: String
    let bytes: Int64?

    @Environment(\.attachmentStore) private var store
    @Environment(\.attachmentFetcher) private var fetcher
    @ScaledMetric(relativeTo: .body) private var scaledBox = RickSize.hitTarget
    @State private var state = TransferState.checking
    @State private var download: Task<Void, Never>?
    @State private var preview: URL?

    private enum TransferState: Equatable {
        case checking, remote, downloading(Double), failed, local
    }

    private static let boxCap = 1.5
    private static let size = ByteCountFormatStyle(style: .file)
    private static let percent = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))

    var body: some View {
        Button(action: tap) {
            HStack(spacing: RickSpacing.sm) {
                glyph
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(verbatim: name).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).lineLimit(2).truncationMode(.middle)
                    Text(verbatim: detail).font(.rickFootnote).foregroundStyle(state == .failed ? Color.rickError : Color.rickTextSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                control
            }
            .padding(RickSpacing.md)
            .background(Color.rickSurfaceActive, in: RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
        }
        .buttonStyle(.plain)
        .trackedQuickLook($preview)
        .task(id: file) { await checkLocal() }
        .accessibilityLabel(Text(verbatim: "\(name), \(detail)"))
        .accessibilityHint(hint)
    }

    private var box: CGFloat { min(scaledBox, RickSize.hitTarget * Self.boxCap) }
    private var local: Bool { state == .local }

    private var glyph: some View {
        Image(systemName: "doc")
            .font(.rickTabGlyph)
            .foregroundStyle(local ? Color.rickSuccess : Color.rickTextSecondary)
            .frame(width: box, height: box)
            .background(local ? Color.rickSuccess.opacity(RickOpacity.wash) : Color.rickSurface, in: RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous))
    }

    @ViewBuilder
    private var control: some View {
        switch state {
        case .remote: Image(systemName: "arrow.down.circle").font(.rickTabGlyph).foregroundStyle(Color.rickAccent).frame(width: box, height: box)
        case .failed: Image(systemName: "arrow.clockwise.circle").font(.rickTabGlyph).foregroundStyle(Color.rickError).frame(width: box, height: box)
        case .downloading(let fraction): DownloadRing(fraction: fraction).frame(width: box, height: box)
        case .checking, .local: EmptyView()
        }
    }

    private var detail: String {
        var parts = [URL(fileURLWithPath: name).pathExtension.uppercased()]
        if let bytes { parts.append(bytes.formatted(Self.size)) }
        switch state {
        case .downloading(let fraction): parts.append(fraction.formatted(Self.percent))
        case .failed: parts.append(String(localized: "Couldn't download"))
        case .checking, .remote, .local: break
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var hint: Text {
        switch state {
        case .remote, .failed: Text("Downloads the file")
        case .downloading: Text("Stops the download")
        case .local: Text("Opens the file")
        case .checking: Text(verbatim: "")
        }
    }

    /// A file with no stored copy (its text is in the message) has nothing to open or download, so it stays at `.checking` and a tap does nothing.
    private func checkLocal() async {
        guard !file.isEmpty else { return }
        guard let directory = store?.directory else { state = .remote; return }
        let url = directory.appendingPathComponent(file)
        let present = await Task.detached { FileManager.default.fileExists(atPath: url.path) }.value
        if state == .checking { state = present ? .local : .remote }
    }

    private func tap() {
        switch state {
        case .checking: break
        case .local: preview = store?.directory.appendingPathComponent(file)
        case .remote, .failed: startDownload()
        case .downloading:
            download?.cancel()
            download = nil
            state = .remote
        }
    }

    private func startDownload() {
        guard let fetcher else { state = .failed; return }
        state = .downloading(0)
        download = Task {
            do {
                _ = try await fetcher.ensure(file: file) { fraction in
                    Task { @MainActor in if case .downloading = state { state = .downloading(fraction) } }
                }
                if !Task.isCancelled { state = .local }
            } catch {
                if !Task.isCancelled { state = .failed }
            }
            download = nil
        }
    }
}

private struct DownloadRing: View {
    let fraction: Double
    @ScaledMetric(relativeTo: .body) private var side = RickSize.closeButton

    var body: some View {
        ZStack {
            Circle().stroke(Color.rickStroke, lineWidth: RickSize.rule)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(Color.rickAccent, style: StrokeStyle(lineWidth: RickSize.rule, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: "stop.fill").font(.rickGlyph).foregroundStyle(Color.rickAccent)
        }
        .frame(width: side, height: side)
    }
}

extension View {
    /// Quick Look, with the file it shows told to the thread so the attachment cache never evicts a file that is open.
    func trackedQuickLook(_ url: Binding<URL?>) -> some View {
        modifier(TrackedQuickLook(url: url))
    }
}

private struct TrackedQuickLook: ViewModifier {
    @Binding var url: URL?
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            .quickLookPreview($url)
            .onChange(of: url) { old, new in app.thread.previewChanged(from: old, to: new) }
    }
}
