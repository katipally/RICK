import ActivityKit
import AppIntents
import RLink
import SwiftUI
import WidgetKit

struct RunLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RickActivityAttributes.self) { context in
            LockScreenView(state: context.state, stale: context.isStale)
                .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Image(systemName: icon(context.state)).foregroundStyle(.orange) }
                DynamicIslandExpandedRegion(.trailing) { Text(count(context.state)).font(.caption).foregroundStyle(.secondary) }
                DynamicIslandExpandedRegion(.center) { Text(headline(context.state)).font(.headline).lineLimit(2) }
                DynamicIslandExpandedRegion(.bottom) {
                    if let ask = context.state.ask, !context.isStale { AskButtons(ask: ask) }
                    else if context.isStale { Text("Open Rick for the latest.").font(.caption).foregroundStyle(.secondary) }
                }
            } compactLeading: {
                Image(systemName: icon(context.state)).foregroundStyle(.orange)
            } compactTrailing: {
                Text(count(context.state)).monospacedDigit()
            } minimal: {
                Image(systemName: icon(context.state)).foregroundStyle(.orange)
            }
            .keylineTint(.orange)
        }
    }
}
