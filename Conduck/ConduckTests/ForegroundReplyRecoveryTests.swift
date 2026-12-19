// SPDX-License-Identifier: Apache-2.0

// Model process loss by replacing the coordinator while retaining the same
// isolated defaults and message store. No network request or real app state.

import XCTest
@testable import Conduck

@MainActor
final class ForegroundReplyRecoveryTests: XCTestCase {
    func testOnlyTheInterruptedLocalTurnBecomesRetryableOnLaunch() async throws {
        let defaults = InMemoryDefaultsStore()
        let store = ConversationStore(inMemory: true)
        let id = try await store.createConversation(backend: "openclaw").id
        let interrupted = try await store.appendMessage(
            role: "user", text: "lost", conversationID: id, sourceDevice: "iphone-text", status: "sending")
        let sibling = try await store.appendMessage(
            role: "user", text: "background", conversationID: id, sourceDevice: "iphone-text", status: "sending")
        let oldAttempt = try XCTUnwrap(interrupted.deliveryAttemptID)
        ForegroundReplyRecovery(defaults: defaults).begin(messageID: interrupted.id, deliveryAttemptID: oldAttempt)

        let relaunch = ForegroundReplyRecovery(defaults: defaults)
        await relaunch.recoverAtLaunch(store: store)?.value

        let messages = try await store.fetchMessages(for: id)
        XCTAssertEqual(messages.count, 2)
        let failed = try XCTUnwrap(messages.first { $0.id == interrupted.id })
        XCTAssertEqual(failed.status, "failed")
        XCTAssertNotEqual(try XCTUnwrap(failed.deliveryAttemptID), oldAttempt)
        XCTAssertEqual(messages.first { $0.id == sibling.id }?.status, "sending")
        XCTAssertTrue(defaults.dictionaryRepresentation().isEmpty)
    }

    func testLateCleanupCannotFailANewerRetryOrEraseItsMarker() async throws {
        let defaults = InMemoryDefaultsStore()
        let store = ConversationStore(inMemory: true)
        let id = try await store.createConversation(backend: "openclaw").id
        let turn = try await store.appendMessage(
            role: "user", text: "retry", conversationID: id, sourceDevice: "iphone-text", status: "sending")
        let first = try XCTUnwrap(turn.deliveryAttemptID)
        ForegroundReplyRecovery(defaults: defaults).begin(messageID: turn.id, deliveryAttemptID: first)
        await store.markPendingUserTurn(messageID: turn.id, to: "failed")
        let claimed = await store.beginRetry(messageID: turn.id)
        XCTAssertTrue(claimed)

        let launch = ForegroundReplyRecovery(defaults: defaults)
        await launch.recoverAtLaunch(store: store)?.value
        let retried = try await store.fetchMessage(id: turn.id, in: id)
        XCTAssertEqual(retried?.status, "sending")
        let second = try XCTUnwrap(retried?.deliveryAttemptID)
        launch.begin(messageID: turn.id, deliveryAttemptID: second)
        launch.end(messageID: turn.id, deliveryAttemptID: first)

        await ForegroundReplyRecovery(defaults: defaults).recoverAtLaunch(store: store)?.value
        let recovered = try await store.fetchMessage(id: turn.id, in: id)
        XCTAssertEqual(recovered?.status, "failed")
    }

    func testRelaunchIgnoresCommittedRepliesAndNewProcessSends() async throws {
        let defaults = InMemoryDefaultsStore()
        let store = ConversationStore(inMemory: true)
        let id = try await store.createConversation(backend: "openclaw").id
        let sent = try await store.appendMessage(
            role: "user", text: "saved", conversationID: id, sourceDevice: "mac-text", status: "sending")
        let live = try await store.appendMessage(
            role: "user", text: "new", conversationID: id, sourceDevice: "mac-text", status: "sending")
        ForegroundReplyRecovery(defaults: defaults).begin(
            messageID: sent.id, deliveryAttemptID: try XCTUnwrap(sent.deliveryAttemptID))
        await store.markPendingUserTurn(messageID: sent.id, to: "sent")

        let launch = ForegroundReplyRecovery(defaults: defaults)
        let recovery = launch.recoverAtLaunch(store: store)
        let attempt = try XCTUnwrap(live.deliveryAttemptID)
        launch.begin(messageID: live.id, deliveryAttemptID: attempt)
        await recovery?.value
        XCTAssertNil(launch.recoverAtLaunch(store: store))
        let messages = try await store.fetchMessages(for: id)
        XCTAssertEqual(messages.first { $0.id == sent.id }?.status, "sent")
        XCTAssertEqual(messages.first { $0.id == live.id }?.status, "sending")
        XCTAssertFalse(defaults.dictionaryRepresentation().isEmpty)
        launch.end(messageID: live.id, deliveryAttemptID: attempt)
        XCTAssertTrue(defaults.dictionaryRepresentation().isEmpty)
    }
}
