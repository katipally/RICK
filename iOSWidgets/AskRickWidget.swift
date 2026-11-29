import AppIntents
import SwiftUI
import WidgetKit

/// The Home Screen and Lock Screen launcher: an "Ask Rick" pill that opens a new chat, and round buttons for voice, camera, photos and a new chat. Nothing in it changes, so it never asks to be reloaded.
struct AskRickWidget: Widget {
    static let kind = "com.katipally.rick.widget.ask"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: LauncherProvider()) { _ in
            LauncherView()
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Ask Rick")
        .description("Ask, talk, take a photo or start a new chat in one tap.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

private struct LauncherEntry: TimelineEntry { let date = Date.now }

private struct LauncherProvider: TimelineProvider {
    func placeholder(in context: Context) -> LauncherEntry { LauncherEntry() }
    func getSnapshot(in context: Context, completion: @escaping (LauncherEntry) -> Void) { completion(LauncherEntry()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<LauncherEntry>) -> Void) {
        completion(Timeline(entries: [LauncherEntry()], policy: .never))
    }
}

private enum Launch {
    static let newChat = URL(string: "rick://new")!
    static let camera = URL(string: "rick://camera")!
    static let photos = URL(string: "rick://photos")!
}

private struct LauncherView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.showsWidgetContainerBackground) private var showsBackground

    var body: some View {
        switch family {
        case .accessoryCircular:
            Button(intent: StartVoiceIntent()) {
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "mic.fill").font(.title3)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Talk to Rick")
        case .accessoryRectangular:
            HStack(spacing: 8) {
                Image(systemName: "sparkle").font(.title3).widgetAccentable()
                VStack(alignment: .leading, spacing: 0) {
                    Text("Ask Rick").font(.headline).widgetAccentable()
                    Text("Type a question").font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .widgetURL(Launch.newChat)
        case .systemMedium:
            VStack(spacing: 12) {
                AskPill(showsBackground: showsBackground)
                HStack(spacing: 12) {
                    VoiceButton(showsBackground: showsBackground)
                    RoundLink("Camera", symbol: "camera.fill", to: Launch.camera, showsBackground: showsBackground)
                    RoundLink("Photos", symbol: "photo.fill", to: Launch.photos, showsBackground: showsBackground)
                    RoundLink("New chat", symbol: "square.and.pencil", to: Launch.newChat, showsBackground: showsBackground)
                }
            }
        default:
            VStack(spacing: 12) {
                AskPill(showsBackground: showsBackground)
                VoiceButton(showsBackground: showsBackground)
            }
            .widgetURL(Launch.newChat)
        }
    }
}

private extension View {
    /// A fill that stays visible when the system takes the widget's background away (clear style, StandBy).
    func launcherFill<S: Shape>(_ shape: S, showsBackground: Bool) -> some View {
        background(Color.primary.opacity(showsBackground ? 0.1 : 0.22), in: shape)
    }
}

private struct AskPill: View {
    let showsBackground: Bool

    var body: some View {
        Link(destination: Launch.newChat) {
            HStack(spacing: 6) {
                Image(systemName: "sparkle").widgetAccentable()
                Text("Ask Rick").lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 0)
            }
            .font(.headline)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .launcherFill(Capsule(), showsBackground: showsBackground)
        }
        .frame(maxHeight: 48)
    }
}

private struct VoiceButton: View {
    let showsBackground: Bool

    var body: some View {
        Button(intent: StartVoiceIntent()) {
            Image(systemName: "mic.fill")
                .font(.title2)
                .widgetAccentable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .launcherFill(Circle(), showsBackground: showsBackground)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Talk to Rick")
    }
}

private struct RoundLink: View {
    let label: LocalizedStringKey
    let symbol: String
    let url: URL
    let showsBackground: Bool

    init(_ label: LocalizedStringKey, symbol: String, to url: URL, showsBackground: Bool) {
        (self.label, self.symbol, self.url, self.showsBackground) = (label, symbol, url, showsBackground)
    }

    var body: some View {
        Link(destination: url) {
            Image(systemName: symbol)
                .font(.title2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .launcherFill(Circle(), showsBackground: showsBackground)
        }
        .accessibilityLabel(label)
    }
}
