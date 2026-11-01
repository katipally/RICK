@testable import Rick
import AppKit
import SwiftUI
import XCTest

/// Real-time replay of a streamed reply, offscreen. Skipped unless `TEST_RUNNER_RICK_STREAM_BENCH=1` is set for xcodebuild.
@MainActor
final class StreamingBenchTests: XCTestCase {
    @MainActor @Observable final class Feed { var text = "" }
    @MainActor final class Heights {
        var raw: [(time: Double, height: Double)] = []
        var settled: [(time: Double, height: Double)] = []
        private var task: Task<Void, Never>?
        /// Same hop as `HomeView.reportBodyHeight`: only the height left after this turn's layout passes is reported.
        func report(_ height: Double) {
            raw.append((ProcessInfo.processInfo.systemUptime, height))
            task?.cancel()
            task = Task { await Task.yield(); if !Task.isCancelled { settled.append((ProcessInfo.processInfo.systemUptime, height)) } }
        }
    }

    private struct Host: View {
        let feed: Feed
        let heights: Heights
        var body: some View {
            FadingMarkdown(text: feed.text, streaming: true)
                .frame(width: 412, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.report(Double($0)) }
                .frame(width: 600, height: 800, alignment: .bottom)
        }
    }

    static func snapshots(words: Int, wordsPerSnapshot: Int) -> [String] {
        var blocks: [String] = []
        var count = 0, n = 0
        while count < words {
            n += 1
            let body = (0..<(40 + n % 30)).map { "word\(($0 * 7 + n) % 97)" }.joined(separator: " ")
            let block: String
            switch n % 5 {
            case 0: block = "## Section \(n) heading"
            case 1, 2: block = "A paragraph with **bold \(n)** and `code\(n)` and a [link](https://example.com/\(n)) \(body)."
            case 3: block = (1...4).map { "- item \($0) of \(n): \(body.prefix(60))" }.joined(separator: "\n")
            default: block = "```swift\nlet value\(n) = compute(\(n))\nprint(value\(n))\n```"
            }
            blocks.append(block)
            count += block.split(whereSeparator: \.isWhitespace).count
        }
        let all = blocks.joined(separator: "\n\n")
        var out: [String] = []
        var index = all.startIndex
        while index < all.endIndex {
            var taken = 0
            while index < all.endIndex, taken < wordsPerSnapshot {
                guard let space = all[index...].firstIndex(where: \.isWhitespace) else { index = all.endIndex; break }
                index = all.index(after: space)
                taken += 1
            }
            out.append(String(all[..<index]))
        }
        return out
    }

    private func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
    }

    private func bench(words: Int) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RICK_STREAM_BENCH"] == "1", "set TEST_RUNNER_RICK_STREAM_BENCH=1")
        let snaps = Self.snapshots(words: words, wordsPerSnapshot: 3)
        let feed = Feed(), heights = Heights()
        let host = NSHostingView(rootView: Host(feed: feed, heights: heights))
        let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 600, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        try await Task.sleep(for: .milliseconds(300))
        func flush() {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
        }
        var update: [Double] = [], paint: [Double] = []
        heights.raw = []; heights.settled = []
        let t0 = ProcessInfo.processInfo.systemUptime
        for (i, text) in snaps.enumerated() {
            let a = ProcessInfo.processInfo.systemUptime
            feed.text = text
            flush()
            let b = ProcessInfo.processInfo.systemUptime
            host.cacheDisplay(in: host.bounds, to: rep)
            let c = ProcessInfo.processInfo.systemUptime
            update.append((b - a) * 1000); paint.append((c - b) * 1000)
            try await Task.sleep(for: .seconds(max(0.001, t0 + Double(i + 1) * 0.05 - ProcessInfo.processInfo.systemUptime)))
        }
        window.orderOut(nil)
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        func stats(_ v: [Double]) -> String { "mean=\(String(format: "%.1f", v.reduce(0, +) / Double(v.count))) p95=\(String(format: "%.1f", percentile(v, 0.95))) max=\(String(format: "%.1f", v.max() ?? 0))" }
        let fifth = max(1, update.count / 5)
        print("BENCH words=\(words) snapshots=\(snaps.count)")
        print("BENCH update_ms \(stats(update)) over16.7=\(update.filter { $0 > 16.7 }.count) by fifth of the reply: \((0..<5).map { k in String(format: "%.1f", update[k * fifth..<min(update.count, (k + 1) * fifth)].reduce(0, +) / Double(fifth)) })")
        print("BENCH paint_ms  \(stats(paint))")
        for (name, series) in [("raw", heights.raw), ("settled", heights.settled)] {
            let steps = zip(series, series.dropFirst()).map { $1.height - $0.height }.filter { $0 != 0 }
            print("BENCH height reports \(name): \(series.count) (\(String(format: "%.1f", Double(series.count) / elapsed))/s) changes=\(steps.count) decreases=\(steps.filter { $0 < 0 }.count) largest step=\(steps.map(abs).max() ?? 0)pt")
        }
    }

    func testBench400() async throws { try await bench(words: 400) }
    func testBench2500() async throws { try await bench(words: 2500) }
}
