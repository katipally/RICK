import CloudKit
import Foundation
import Testing
@testable import RLink

@Suite("iCloud relay records")
struct RelayRecordTests {
    private let mac = UUID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func roundTrip<T: RelayModel & Equatable>(_ model: T) throws -> (T, CKRecord) {
        let record = model.record(in: Relay.zoneID)
        #expect(record.recordType == T.recordType && record.recordID.recordName == model.recordName)
        return (try #require(T(record)), record)
    }

    @Test func macKeepsEndpointsAndNameInEncryptedFields() throws {
        let value = RelayMac(macID: mac, name: "Yash's Mac", publicKey: Data(repeating: 7, count: 32),
                             endpoints: [Endpoint(host: "mac.local", port: 6768, kind: .lan), Endpoint(host: "100.64.0.2", port: 6768, kind: .tailscale)], updatedAt: now)
        let (back, record) = try roundTrip(value)
        #expect(back == value && back.offers(.punch))
        #expect(record["name"] == nil && record["endpoints"] == nil)
        #expect(record["publicKey"] != nil && record["features"] as? [String] == ["punch"])
    }

    @Test func macFromBeforeFeaturesOffersNone() throws {
        let record = RelayMac(macID: mac, name: "m", publicKey: Data(repeating: 7, count: 32), endpoints: [], updatedAt: now).record(in: Relay.zoneID)
        record["features"] = nil
        let back = try #require(RelayMac(record))
        #expect(back.features.isEmpty && !back.offers(.punch))
        #expect(try roundTrip(RelayMac(macID: mac, name: "m", publicKey: Data(), endpoints: [], features: [], updatedAt: now)).1["features"] == nil)
    }

    @Test func deviceCarriesAcksAndHidesItsName() throws {
        let other = UUID()
        let value = RelayDevice(deviceID: UUID(), name: "iPhone", publicKey: Data(repeating: 1, count: 32), platform: "iOS", createdAt: now, ackedBy: [mac, other])
        let (back, record) = try roundTrip(value)
        #expect(back == value && record["name"] == nil)
        let (fresh, freshRecord) = try roundTrip(RelayDevice(deviceID: UUID(), name: "Watch", publicKey: Data(), platform: "watchOS", createdAt: now))
        #expect(fresh.ackedBy.isEmpty && freshRecord["ackedBy"] == nil)
    }

    @Test func pushKeepsItsTokenEncryptedAndAllowedOptional() throws {
        let device = UUID()
        let value = RelayPush(deviceID: device, alertToken: "ab12", sandbox: true, allowed: false, updatedAt: now)
        let (back, record) = try roundTrip(value)
        #expect(back == value && record["alertToken"] == nil && record.recordID.recordName == "push.\(device.uuidString)")
        let (unknown, unknownRecord) = try roundTrip(RelayPush(deviceID: device, alertToken: "ab12", sandbox: false, allowed: nil, updatedAt: now))
        #expect(unknown.allowed == nil && unknownRecord["allowed"] == nil && unknown.sandbox == false)
        #expect(RelayItem(record) == .push(value) && RelayItem.push(value).expiresAt == nil)
        record.encryptedValues["alertToken"] = nil
        #expect(RelayPush(record) == nil)
    }

    @Test func pushCarriesTheLiveActivityAndStartTokensEncryptedAndAnOlderPhoneLeavesThemOut() throws {
        let device = UUID()
        let value = RelayPush(deviceID: device, alertToken: "ab12", liveActivityToken: "cd34", startToken: "ef56", sandbox: true, allowed: true, updatedAt: now)
        let (back, record) = try roundTrip(value)
        #expect(back == value && record["liveActivityToken"] == nil && record["startToken"] == nil)
        #expect(record.encryptedValues["liveActivityToken"] as String? == "cd34" && record.encryptedValues["startToken"] as String? == "ef56")
        let (older, olderRecord) = try roundTrip(RelayPush(deviceID: device, alertToken: "ab12", sandbox: true, allowed: nil, updatedAt: now))
        #expect(older.liveActivityToken == nil && older.startToken == nil && olderRecord.encryptedValues["startToken"] as String? == nil)
        record.encryptedValues["liveActivityToken"] = nil
        #expect(RelayPush(record)?.liveActivityToken == nil && RelayPush(record)?.startToken == "ef56")
    }

    @Test func incompleteOrForeignRecordsAreRefused() {
        let zone = Relay.zoneID
        let empty = CKRecord(recordType: RelayDevice.recordType, recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: zone))
        #expect(RelayDevice(empty) == nil && RelayItem(empty) == nil)
        let unknown = CKRecord(recordType: "Other", recordID: CKRecord.ID(recordName: "x", zoneID: zone))
        #expect(RelayItem(unknown) == nil)
    }

    @Test func itemsKnowTheirExpiry() throws {
        let offer = RelayOffer(macID: mac, deviceID: UUID(), info: PunchInfo(nat: .unknown, candidates: []), createdAt: now)
        #expect(RelayItem.offer(offer).expiresAt == now.addingTimeInterval(RelayOffer.lifetime))
        #expect(RelayItem.mac(RelayMac(macID: mac, name: "m", publicKey: Data(), endpoints: [])).expiresAt == nil)
        #expect(RelayItem.offer(offer).model.recordName == offer.recordName)
    }
}

@Suite("iCloud relay rules")
struct RelayRuleTests {
    private let mac = UUID()
    private let now = Date()

    @Test func pollingNeverLeansOnAPushAndQuickensForWhoeverWaits() {
        let meeting = Relay.pollInterval(waiting: true, meeting: true), waiting = Relay.pollInterval(waiting: true), idle = Relay.pollInterval(waiting: false)
        #expect(meeting == Relay.meetInterval && meeting < waiting && waiting < idle)
        #expect(Relay.pollInterval(waiting: false, meeting: true) == meeting)
        #expect(idle <= 60)
    }

    @Test func legacyRecordsAreNamedByTypeSoTheMacCanDeleteThem() {
        let zone = Relay.zoneID
        for type in ["Up", "Down", "Approval", "Decision", "Alert"] {
            #expect(RelayItem.legacy.contains(type) && RelayItem(CKRecord(recordType: type, recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: zone))) == nil)
        }
        #expect(![RelayMac.recordType, RelayDevice.recordType, RelayOffer.recordType, RelayAnswer.recordType].contains { RelayItem.legacy.contains($0) })
    }

    @Test func failuresSortByWhatTheCallerDoes() {
        func failure(_ code: CKError.Code, _ info: [String: Any] = [:]) -> RelayFailure { RelayFailure(CKError(code, userInfo: info)) }
        #expect(failure(.requestRateLimited, [CKErrorRetryAfterKey: 42.0]) == .retry(after: 42))
        #expect(failure(.zoneBusy) == .retry(after: 5))
        #expect(failure(.notAuthenticated) == .signedOut && failure(.quotaExceeded) == .quota && failure(.networkUnavailable) == .offline)
        #expect(failure(.changeTokenExpired) == .tokenExpired && failure(.userDeletedZone) == .zoneMissing && failure(.managedAccountRestricted) == .restricted)
        if case .other = failure(.serverRejectedRequest, [NSLocalizedDescriptionKey: "Bad request"]) {} else { Issue.record("an unrelated rejection stays other") }
        let inner = CKError(.quotaExceeded)
        #expect(failure(.partialFailure, [CKPartialErrorsByItemIDKey: ["a": inner]]) == .quota)
        if case .other = RelayFailure(URLError(.cancelled)) {} else { Issue.record("a non-CloudKit error is reported as other") }
    }

    @Test func theSilentSubscriptionCarriesNoText() throws {
        let silent = try #require(Relay.databaseSubscription().notificationInfo)
        #expect(silent.shouldSendContentAvailable && silent.alertBody == nil && silent.alertLocalizationKey == nil)
    }
}
