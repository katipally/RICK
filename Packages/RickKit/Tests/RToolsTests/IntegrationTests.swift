import Foundation
import Testing
@testable import RTools
import RToolsCore

/// Real EventKit and Contacts, read-only. Off by default so the default run never touches your calendar or contacts.
/// Run with RICK_TOOLS_INTEGRATION=1; the first run asks macOS for access.
private let enabled = ProcessInfo.processInfo.environment["RICK_TOOLS_INTEGRATION"] == "1"

struct SystemIntegrationTests {
    @Test(.enabled(if: enabled)) func calendarRangeReadsWithoutThrowing() async throws {
        let now = Date()
        let events = try await EventKitStore().events(from: now, to: now.addingTimeInterval(7 * 86_400))
        print("INTEGRATION events next 7 days:", events.count)
    }

    @Test(.enabled(if: enabled)) func remindersReadWithoutThrowing() async throws {
        print("INTEGRATION open reminders:", try await EventKitStore().reminders(includeDone: false).count)
    }

    @Test(.enabled(if: enabled)) func contactsSearchReadsWithoutThrowing() async throws {
        print("INTEGRATION contacts matching 'a':", try await LiveContacts().search("a", limit: 3).count)
    }
}
