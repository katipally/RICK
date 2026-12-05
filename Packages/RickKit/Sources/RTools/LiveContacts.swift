@preconcurrency import Contacts
import Foundation
import RChat
import RHome
import RToolsCore
import SQLite3

private func accessError(_ what: String, pane: String) -> ChatError {
    .unavailable("\(what) access is off for Rick. Enable it in System Settings > Privacy & Security > \(pane), then ask again.")
}

public actor LiveContacts: ContactSearching {
    /// One store for the app, so each caller does not register its own with the account daemons.
    public static let shared = LiveContacts()
    /// Created on first use: a store registers with the account daemons, which a Mac that never touches Contacts should not pay for.
    private lazy var store = CNContactStore()
    public init() {}

    public func requestAccess() async { _ = try? await store.requestAccess(for: .contacts) }

    private var card: (item: ContactItem?, read: Bool) = (nil, false)

    /// Drops the kept card, so the next read sees an edit made in Contacts.
    public func forgetOwnCard() { card = (nil, false) }

    private static var keys: [CNKeyDescriptor] { [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactOrganizationNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey].map { $0 as CNKeyDescriptor } }

    /// The person's own card, read once and kept. Not kept when Contacts is not allowed, so allowing it later takes effect.
    private func ownCard() async -> ContactItem? {
        if card.read { return card.item }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return nil }
        nonisolated(unsafe) let store = store
        let item: ContactItem? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: (try? store.unifiedMeContactWithKeys(toFetch: Self.keys)).map(Self.item))
            }
        }
        card = (item, true)
        return item
    }

    /// The emails and phone numbers on the person's own card, then the emails of their system accounts. Empty when none can be read, with no prompt.
    public func myHandles() async -> [String] {
        let card = await ownCard().map { $0.emails + $0.phones } ?? []
        return card + (await accountAddresses()).map(\.address)
    }

    private static let accountTypes: [String: String] = ["com.apple.account.AppleAccount": "Apple ID", "com.apple.account.Google": "mail account", "com.apple.account.IMAP": "mail account",
                                                         "com.apple.account.Exchange": "mail account", "com.apple.account.Yahoo": "mail account", "com.apple.account.AOL": "mail account"]

    /// The Apple ID from the legacy iCloud preferences, then the active accounts the Accounts database lists. The Accounts database is protected, so a signed app without Full Disk Access cannot open it and logs that; an unreadable source adds nothing. O(accounts).
    public func accountAddresses() async -> [OwnAddress] {
        let skipDatabase = accountsDatabaseDenied
        let (addresses, denied) = await Task.detached(priority: .utility) { Self.readAccountAddresses(skipDatabase: skipDatabase) }.value
        accountsDatabaseDenied = skipDatabase || denied
        return addresses
    }

    /// Full Disk Access only takes effect on relaunch, so a refusal holds for the life of the process and is not retried or logged again.
    private var accountsDatabaseDenied = false

    private static func readAccountAddresses(skipDatabase: Bool) -> (addresses: [OwnAddress], denied: Bool) {
        let legacy = (CFPreferencesCopyValue("Accounts" as CFString, "MobileMeAccounts" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [[String: Any]] ?? [])
            .compactMap { $0["AccountID"] as? String }.map { OwnAddress($0, source: "Apple ID") }
        var found = legacy, db: OpaquePointer?, rows: OpaquePointer?
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Accounts/Accounts4.sqlite").path
        var denied = false
        let opened = skipDatabase ? SQLITE_AUTH : sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        if opened != SQLITE_OK {
            denied = opened == SQLITE_AUTH || opened == SQLITE_CANTOPEN || opened == SQLITE_PERM
            if !skipDatabase { RickLog.error("Accounts4.sqlite could not be opened (code \(opened)): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "no handle"). Full Disk Access may be off.") }
        } else {
            sqlite3_busy_timeout(db, 500)
            let sql = "SELECT t.ZIDENTIFIER, a.ZUSERNAME FROM ZACCOUNT a JOIN ZACCOUNTTYPE t ON a.ZACCOUNTTYPE = t.Z_PK WHERE a.ZACTIVE = 1 AND a.ZUSERNAME LIKE '%@%' ORDER BY a.Z_PK"
            let prepared = sqlite3_prepare_v2(db, sql, -1, &rows, nil)
            if prepared != SQLITE_OK {
                RickLog.error("Accounts4.sqlite could not be read (code \(prepared)): \(String(cString: sqlite3_errmsg(db))). Full Disk Access may be off.")
            } else {
                while sqlite3_step(rows) == SQLITE_ROW {
                    guard let type = sqlite3_column_text(rows, 0).map({ String(cString: $0) }), let source = accountTypes[type], let name = sqlite3_column_text(rows, 1).map({ String(cString: $0) }) else { continue }
                    found.append(OwnAddress(name, source: source))
                }
            }
            sqlite3_finalize(rows)
        }
        sqlite3_close(db)
        var seen = Set<String>()
        return (found.filter { $0.address.contains("@") && seen.insert($0.address.lowercased()).inserted }, denied)
    }

    public func me() async throws -> ContactItem? {
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined { _ = try await store.requestAccess(for: .contacts) }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { throw accessError("Contacts", pane: "Contacts") }
        return await ownCard()
    }

    private static func item(_ contact: CNContact) -> ContactItem {
        let name = [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        return ContactItem(name: name.isEmpty ? (contact.nickname.isEmpty ? contact.organizationName : contact.nickname) : name,
                           organization: name.isEmpty ? "" : contact.organizationName,
                           phones: contact.phoneNumbers.map(\.value.stringValue), emails: contact.emailAddresses.map { $0.value as String })
    }

    public func search(_ query: String, limit: Int) async throws -> [ContactItem] {
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined { _ = try await store.requestAccess(for: .contacts) }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { throw accessError("Contacts", pane: "Contacts") }
        nonisolated(unsafe) let predicate: NSPredicate
        if query.contains("@") { predicate = CNContact.predicateForContacts(matchingEmailAddress: query) }
        else if query.filter(\.isNumber).count >= 5, query.allSatisfy({ $0.isNumber || " +-().".contains($0) }) { predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: query)) }
        else { predicate = CNContact.predicateForContacts(matchingName: query) }
        // The fetch blocks on the contacts daemon, so it runs on a dispatch thread; CNContactStore is documented thread-safe for fetches.
        nonisolated(unsafe) let store = store
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try store.unifiedContacts(matching: predicate, keysToFetch: Self.keys).prefix(limit).map(Self.item) })
            }
        }
    }
}
