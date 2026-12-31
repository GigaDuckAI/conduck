// SPDX-License-Identifier: Apache-2.0

// Deletion discloses the account-wide usage cutoff. A failed runtime transition
// must never present as healthy local mode.

import XCTest
@testable import Conduck

@MainActor
final class ContentSyncPresentationTests: XCTestCase {
    func testLocalDeleteAllDisclosesDelayedConversationDeletesAndImmediateUsageScope() {
        let message = String(localized: ContentSyncPresentationPolicy.deleteAllConversations(enabled: false))
        XCTAssertTrue(message.contains("from this device"))
        XCTAssertTrue(message.contains("deletions can sync while turning off is still in progress"))
        XCTAssertTrue(message.contains("turn content sync back on"))
        XCTAssertTrue(message.contains("Usage history is cleared across all your devices"))
    }

    func testReenableConfirmationIncludesOtherDevicesAndOfflineDeletions() {
        let message = String(localized: ContentSyncPresentationPolicy.confirmation(enabling: true))
        XCTAssertTrue(message.contains("any of your devices"))
        XCTAssertTrue(message.contains("current iCloud account"))
        XCTAssertTrue(message.contains("edits and deletions"))
    }

    func testDiagnosticsDistinguishesEffectiveOffFromApplyingAndFailed() {
        let off = DiagnosticsRunner.contentSyncRowState(state: .off, message: nil)
        XCTAssertFalse(off.status.needsAttention)
        XCTAssertTrue(off.detail.contains("off on this device"))
        XCTAssertEqual(DiagnosticsRunner.contentSyncRowState(state: .applying, message: nil).status, .running)
        let failure = DiagnosticsRunner.contentSyncRowState(state: .failed, message: nil)
        XCTAssertTrue(failure.status.needsAttention)
        XCTAssertFalse(failure.detail.contains("off on this device"))
    }

    func testPolicyContentionKeepsLastGoodCopyAndRecoveryRefreshesIt() throws {
        let base = SettingsDependencies.inMemory()
        let gate = PolicyGate()
        let dependencies = SettingsDependencies(defaults: base.defaults, ubiquitous: base.ubiquitous,
            secrets: base.secrets, cloudAvailability: base.cloudAvailability, changes: base.changes,
            contentSyncPolicyLock: gate)
        let preferences = ContentSyncPreferenceStore(dependencies: dependencies)
        let notifications = NotificationCenter()
        let snapshot = ContentSyncPresentationSnapshot(preferences: preferences, notifications: notifications)
        XCTAssertTrue(snapshot.isEnabled)

        gate.setReadable(false)
        notifications.post(name: .contentSyncPreferenceDidChange, object: nil)
        XCTAssertTrue(snapshot.isEnabled, "Unreadable policy must not be cached as an explicit OFF.")

        let off = ContentSyncPreference(enabled: false, revision: 100, identifier: UUID())
        base.ubiquitous.set(try JSONEncoder().encode(off), forKey: ContentSyncPreferenceStore.storageKey)
        gate.setReadable(true)
        notifications.post(name: .contentSyncStateDidChange, object: nil)
        XCTAssertFalse(snapshot.isEnabled, "Recovery must refresh even without another preference event.")
    }

    func testNonParticipatingStoreDoesNotReportAnEndlessTransition() async {
        let store = ConversationStore(inMemory: true)
        let state = await store.currentContentSyncState()
        XCTAssertEqual(state.phase, .off)
        XCTAssertFalse(state.desiredEnabled)
    }

    private nonisolated final class PolicyGate: ContentSyncPolicyLock, @unchecked Sendable {
        private let mutex = NSLock()
        private var readable = true
        func setReadable(_ value: Bool) { mutex.withLock { readable = value } }
        func lock() -> Bool { mutex.withLock { readable } }
        func unlock() {}
    }
}
