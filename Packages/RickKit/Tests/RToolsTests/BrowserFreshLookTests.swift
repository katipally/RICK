import Foundation
import RChat
import Testing
@testable import RBrowser

@MainActor
struct BrowserFreshLookTests {
    private static let freshLook = ChatError.invalidRequest("The person had the page. Read it again before acting.")

    private func failure(_ work: () async throws -> Void) async -> ChatError? {
        do { try await work(); return nil } catch { return error as? ChatError }
    }

    @Test func actingAfterThePersonGivesThePageBackWaitsForARead() async throws {
        var options = WebKitOptions()
        options.isPrivate = true
        let browser = WebKitBrowser(options: options)
        _ = try await browser.open(try #require(URL(string: "about:blank")), newTab: true)
        browser.takeOver()
        #expect(browser.activity?.holder == .person)
        browser.giveBack()

        let acts: [() async throws -> Void] = [{ _ = try await browser.click("e1") }, { _ = try await browser.pressKey("Enter") }, { _ = try await browser.scroll("down") }]
        for act in acts {
            #expect(await failure(act) == Self.freshLook)
        }

        _ = try await browser.snapshot(fresh: true)
        #expect(await failure { _ = try await browser.click("e1") } != Self.freshLook)
        await browser.close()
    }

    @Test func aBackgroundPauseNeedsNoFreshLook() async throws {
        var options = WebKitOptions()
        options.isPrivate = true
        let browser = WebKitBrowser(options: options)
        _ = try await browser.open(try #require(URL(string: "about:blank")), newTab: true)
        browser.pause(for: .background)
        browser.giveBack()
        browser.resume()
        #expect(await failure { _ = try await browser.scroll("down") } != Self.freshLook)
        await browser.close()
    }
}
