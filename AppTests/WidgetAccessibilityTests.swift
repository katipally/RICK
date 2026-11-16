@testable import Rick
import AppKit
import RCore
import SwiftUI
import XCTest

/// A card's image part in a hosting view, read the way VoiceOver reads it: one description per part, from the caption when there is one and from the icon when there is not.
@MainActor
final class WidgetAccessibilityTests: XCTestCase {
    private func mount(_ json: String, fallback: String) async throws -> NSView {
        let card = WidgetCard(id: "w1", tree: try WidgetTree(json: json), fallback: fallback)
        let host = NSHostingView(rootView: WidgetView(card: card, send: nil).frame(width: 300).padding(20))
        host.frame = NSRect(x: 0, y: 0, width: 340, height: 160)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        window.orderFrontRegardless()
        addTeardownBlock { window.orderOut(nil); window.contentView = nil }
        NSApp.perform(NSSelectorFromString("accessibilitySetEnhancedUserInterfaceAttribute:"), with: NSNumber(value: true))
        let end = Date.now.addingTimeInterval(1)
        while Date.now < end { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
        return host
    }

    private func leaves(of json: String, fallback: String = "") async throws -> [String] {
        let host = try await mount(json, fallback: fallback)
        func attribute(_ node: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
        }
        func walk(_ node: Any, _ depth: Int) -> [String] {
            guard depth < 60, let object = node as? NSObject else { return [] }
            let kids = attribute(object, "accessibilityChildren") as? [Any] ?? []
            let text = ["accessibilityTitle", "accessibilityLabel", "accessibilityValue"].compactMap { attribute(object, $0) as? String }.first { !$0.isEmpty }
            return kids.flatMap { walk($0, depth + 1) } + (kids.isEmpty ? [text ?? ""] : [])
        }
        return (host.accessibilityChildren() ?? []).flatMap { walk($0, 0) }
    }

    /// The label of the one element a card exposes around its parts.
    private func cardLabel(of json: String, fallback: String) async throws -> String? {
        let host = try await mount(json, fallback: fallback)
        let selector = NSSelectorFromString("accessibilityLabel")
        guard let first = host.accessibilityChildren()?.first as? NSObject, first.responds(to: selector) else { return nil }
        return first.perform(selector)?.takeUnretainedValue() as? String
    }

    func testACaptionedIconIsReadOnceAsItsCaption() async throws {
        let read = try await leaves(of: #"{"type":"image","symbol":"calendar","text":"Next week"}"#)
        XCTAssertEqual(read, ["Next week"])
    }

    func testAnIconAloneIsReadByItsSymbol() async throws {
        let read = try await leaves(of: #"{"type":"image","symbol":"calendar"}"#)
        XCTAssertEqual(read.count, 1, read.joined(separator: "\n"))
        XCTAssertFalse(read[0].isEmpty, "an icon with no caption must not be silent")
    }

    func testAnImageOnlyCardIsOneElementReadByItsSpokenWords() async throws {
        let json = #"{"type":"row","children":[{"type":"image","symbol":"sun.max"},{"type":"image","symbol":"moon"}]}"#
        let fallback = WidgetCard.fallback("", for: try WidgetTree(json: json))
        let label = try await cardLabel(of: json, fallback: fallback)
        XCTAssertEqual(label, "sun max\nmoon")
    }

    func testACardSavedBeforeItHadWordsStillReadsItsContent() async throws {
        let label = try await cardLabel(of: #"{"type":"image","symbol":"calendar.badge.clock"}"#, fallback: "")
        XCTAssertEqual(label, "calendar badge clock")
    }
}
