// SPDX-License-Identifier: Apache-2.0

// Coordinator groups are a view of ordinary gateway-bound chats. Cover the
// display projection separately from the much smaller set of prior tasks a
// voice or text routing decision may consult. SQLite exercises pinned reads
// and persistence across a process restart, without a live cloud account.

import CoreData
import XCTest
@testable import Conduck

final class CoordinatorStoreTests: XCTestCase {
    private let home = ConversationRecord.coordinatorHomeID

    func testTopicsStayDisjointFromDirectChatsAndClonesEvenOnTheSameGateway() async throws {
        let store = ConversationStore(inMemory: true)
        let topic = UUID()
        let a = try await store.createConversation(backend: "hermes", coordinatorID: home, coordinatorSeal: "test")
        let b = try await store.createConversation(backend: "hermes", coordinatorID: topic)
        let direct = try await store.createConversation(backend: "hermes")
        for chat in [a, b, direct] {
            _ = try await store.appendMessage(role: "user", text: "Check backup",
                                              conversationID: chat.id, sourceDevice: "phone")
        }
        let clone = try await store.cloneConversation(id: a.id, toBackend: "openclaw")
        let all = try await store.fetchCoordinatorConversations()
        XCTAssertEqual(Set(all.map(\.id)), [a.id, b.id])
        let homeTimeline = try await store.fetchCoordinatorTimeline(id: home)
        XCTAssertEqual(homeTimeline.conversations.map(\.id), [a.id])
        XCTAssertEqual(Array(homeTimeline.messagesByConversation.keys), [a.id])
        let otherTasks = try await store.fetchCoordinatorTasks(id: topic)
        XCTAssertEqual(otherTasks.map(\.conversation.id), [b.id])
        let savedClone = try await store.fetchConversation(id: clone.conversation.id)
        XCTAssertEqual(savedClone?.backend, "openclaw")
        XCTAssertNil(savedClone?.coordinatorID)
        XCTAssertNil(savedClone?.coordinatorSeal)
        let user = try await store.appendMessage(role: "user", text: "And yesterday?",
                                                 conversationID: a.id, sourceDevice: "watch", status: "sending")
        let rows = try await store.fetchConversations(activity: .turnStates)
        let updated = try XCTUnwrap(rows.first { $0.id == a.id })
        XCTAssertEqual(updated.coordinatorID, home)
        XCTAssertEqual(updated.coordinatorSeal, "test")
        XCTAssertEqual(updated.newestSendingAt, user.createdAt)
        XCTAssertEqual(updated.backend, "hermes")
    }

    func testSQLiteRelaunchKeepsNewestUserTaskDespiteLateAnswerAndLongerHistory() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("coordinator-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Conversations.sqlite")
        let store = ConversationStore(storeURL: url)
        let first = try await store.createConversation(backend: "hermes", coordinatorID: home)
        _ = try await store.appendMessage(role: "user", text: "Read server logs",
                                          conversationID: first.id, sourceDevice: "phone")
        let second = try await store.createConversation(backend: "openclaw", coordinatorID: home, coordinatorSeal: "test")
        let opening = "Forecast for Tallinn\nThis second line is missing from the list title"
        _ = try await store.appendMessage(role: "user", text: opening,
                                          conversationID: second.id, sourceDevice: "phone", status: "sent")
        // More follow-ups than the index limit. Both tasks must still fit.
        for _ in 0..<3 {
            _ = try await store.appendMessage(role: "user", text: "And tomorrow?",
                                              conversationID: second.id, sourceDevice: "phone")
        }
        let latest = try await store.appendMessage(role: "user", text: "And next week?",
                                                   conversationID: second.id, sourceDevice: "phone")
        let response = try await store.appendMessage(role: "agent", text: "Sun",
                                                     conversationID: second.id, sourceDevice: "phone")
        // Distinct arrival timestamps even when the store finishes all the
        // second conversation's writes within one wall-clock millisecond.
        try await Task.sleep(for: .milliseconds(20))
        let late = try await store.appendMessage(role: "agent", text: "All clear",
                                                 conversationID: first.id, sourceDevice: "phone")
        try await store._unloadForTesting()
        let reopened = ConversationStore(storeURL: url)
        let timeline = try await reopened.fetchCoordinatorTimeline(id: home, newestLimit: 3)
        XCTAssertEqual(timeline.conversations.map(\.id), [first.id, second.id])
        XCTAssertEqual(timeline.messagesByConversation[first.id]?.map(\.id), [late.id])
        XCTAssertEqual(timeline.messagesByConversation[second.id]?.map(\.id), [latest.id, response.id])
        let tasks = try await reopened.fetchCoordinatorTasks(id: home, limit: 2)
        XCTAssertEqual(tasks.map(\.conversation.id), [second.id, first.id])
        XCTAssertEqual(tasks.first?.userMessageID, latest.id)
        XCTAssertEqual(tasks.first?.userCreatedAt, latest.createdAt)
        XCTAssertEqual(tasks.first?.opening, opening)
        XCTAssertEqual(tasks.first?.conversation.titleSnippet, "Forecast for Tallinn")
        XCTAssertEqual(tasks.first?.conversation.coordinatorSeal, "test")
        XCTAssertEqual(tasks.first?.tailID, response.id)
        XCTAssertEqual(tasks.last?.tailID, late.id)

        // Simulate the app and a Shortcut both having reviewed the same
        // reply before either writer has saved the next turn.
        let reviewed = ConversationStore.CoordinatorGuard(id: home, backend: "openclaw",
                                                          tailID: response.id, seal: "test")
        let accepted = await withTaskGroup(of: Bool.self, returning: Int.self) { writers in
            for source in ["phone", "watch"] {
                writers.addTask {
                    let result = try? await reopened.appendMessage(
                        role: "user", text: "One more question", conversationID: second.id,
                        sourceDevice: source, status: "sending", coordinatorGuard: reviewed
                    )
                    return result != nil
                }
            }
            var count = 0
            for await accepted in writers where accepted { count += 1 }
            return count
        }
        XCTAssertEqual(accepted, 1)
        let updated = try await reopened.fetchMessages(for: second.id)
        XCTAssertEqual(updated.filter { $0.status == "sending" }.count, 1)
        try await reopened._unloadForTesting()
    }

    func testUnsentAndPartlyImportedTasksCannotSupplyFollowUpContext() async throws {
        let store = ConversationStore(inMemory: true)
        for status in ["failed", "sending"] {
            let chat = try await store.createConversation(backend: "openclaw", coordinatorID: home)
            _ = try await store.appendMessage(role: "user", text: "Unsatisfied request",
                                              conversationID: chat.id, sourceDevice: "phone", status: status)
        }
        let mixed = try await store.createConversation(backend: "hermes", coordinatorID: home, coordinatorSeal: "test")
        let incomplete = try await store.createConversation(backend: "hermes", coordinatorID: home)
        for chat in [mixed, incomplete] {
            _ = try await store.appendMessage(role: "user", text: "Existing request",
                                              conversationID: chat.id, sourceDevice: "phone", status: "sent")
        }
        let response = try await store.appendMessage(role: "agent", text: "Existing response",
                                                     conversationID: incomplete.id, sourceDevice: "phone")
        let context = await store.newWriteContext()
        try await context.perform {
            let chats = NSFetchRequest<NSManagedObject>(entityName: "Conversation")
            chats.predicate = NSPredicate(format: "id == %@", mixed.id as CVarArg)
            let row = try XCTUnwrap(context.fetch(chats).first)
            row.setValue(UUID(), forKey: "projectID")
            let messages = NSFetchRequest<NSManagedObject>(entityName: "Message")
            messages.predicate = NSPredicate(format: "id == %@", response.id as CVarArg)
            context.delete(try XCTUnwrap(context.fetch(messages).first))
            try context.save()
        }
        let timeline = try await store.fetchCoordinatorTimeline(id: home)
        XCTAssertEqual(timeline.conversations.count, 3)
        XCTAssertFalse(timeline.conversations.contains { $0.id == mixed.id })
        XCTAssertNil(timeline.messagesByConversation[mixed.id])
        let library = try await store.fetchConversations()
        let blocked = try XCTUnwrap(library.first { $0.id == mixed.id })
        XCTAssertEqual(blocked.coordinatorID, home, "A conflicted task must not be treated as an ordinary direct chat")
        XCTAssertNil(blocked.coordinatorSeal, "The original stamp cannot authorize sending mixed history")
        let tasks = try await store.fetchCoordinatorTasks(id: home)
        XCTAssertEqual(tasks.count, 3)
        XCTAssertFalse(tasks.contains { $0.conversation.id == mixed.id })
        XCTAssertEqual(tasks.filter { $0.opening.isEmpty }.count, 2)
        XCTAssertTrue(tasks.allSatisfy { $0.tailID == nil }, "A projection alone cannot stand in for the missing reply")
    }

    func testEmptyMintCleanupPreservesDirectChatsAndAnyAcceptedTurn() async throws {
        let store = ConversationStore(inMemory: true)
        let direct = try await store.createConversation(backend: "hermes")
        let empty = try await store.createConversation(backend: "hermes", coordinatorID: home)
        let started = try await store.createConversation(backend: "hermes", coordinatorID: home)
        _ = try await store.appendMessage(role: "user", text: "Original request", conversationID: started.id,
                                          sourceDevice: "phone", status: "sending")
        for chat in [direct, empty, started] {
            try await store.discardEmptyCoordinatorTask(id: chat.id)
        }
        do {
            _ = try await store.createConversation(backend: "hermes", coordinatorSeal: "test")
            XCTFail("A direct chat cannot have a routing seal")
        } catch ConversationStore.CoordinatorStoreError.orphanedSeal {}
        let remaining = try await store.fetchConversations()
        XCTAssertEqual(Set(remaining.map(\.id)), [direct.id, started.id])
    }

    func testReviewedAppendRejectsAChangedOwnerSealOrTailWithoutSavingTheDraft() async throws {
        let store = ConversationStore(inMemory: true)
        let chat = try await store.createConversation(backend: "hermes", coordinatorID: home, coordinatorSeal: "known")
        typealias Check = ConversationStore.CoordinatorGuard
        let fresh = Check(id: home, backend: "hermes", tailID: nil, seal: "known")
        _ = try await store.appendMessage(role: "user", text: "Check server", conversationID: chat.id,
                                          sourceDevice: "phone", status: "sent", coordinatorGuard: fresh)
        let reply = try await store.appendMessage(role: "agent", text: "Up", conversationID: chat.id,
                                                  sourceDevice: "phone")
        for stale in [
            fresh,
            Check(id: UUID(), backend: "hermes", tailID: reply.id, seal: "known"),
            Check(id: home, backend: "openclaw", tailID: reply.id, seal: "known"),
            Check(id: home, backend: "hermes", tailID: reply.id, seal: "changed"),
            Check(id: home, backend: "hermes", tailID: UUID(), seal: "known")
        ] {
            do {
                _ = try await store.appendMessage(role: "user", text: "Wrong target", conversationID: chat.id,
                                                  sourceDevice: "watch", status: "sending", coordinatorGuard: stale)
                XCTFail("Unreviewed destination or stale context")
            } catch ConversationStore.CoordinatorStoreError.staleTask {}
        }
        let resume = Check(id: home, backend: "hermes", tailID: reply.id, seal: "known")
        _ = try await store.appendMessage(role: "user", text: "And yesterday?", conversationID: chat.id,
                                          sourceDevice: "watch", status: "sending", coordinatorGuard: resume)
        do {
            _ = try await store.appendMessage(role: "user", text: "Duplicate", conversationID: chat.id,
                                              sourceDevice: "phone", status: "sending", coordinatorGuard: resume)
            XCTFail("A second writer cannot append against the same reviewed tail")
        } catch ConversationStore.CoordinatorStoreError.staleTask {}
        let messages = try await store.fetchMessages(for: chat.id)
        XCTAssertEqual(messages.map(\.text), ["Check server", "Up", "And yesterday?"])
        XCTAssertEqual(messages.last?.status, "sending")
        let tasks = try await store.fetchCoordinatorTasks(id: home)
        XCTAssertEqual(tasks.first?.status, "sending")
        XCTAssertNil(tasks.first?.tailID)
    }
}
