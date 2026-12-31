// SPDX-License-Identifier: Apache-2.0

// Exercises real isolated SQLite reopen, context admission, and cross-process mirror
// registrations. CloudKit is deliberately absent: these tests prove data preservation
// and coordination, not that Apple's daemon stopped or resumed cloud traffic.

import CoreData
import XCTest
@testable import Conduck

final class ContentSyncPersistenceTests: XCTestCase {
    private struct Fixture: Sendable {
        let store: ConversationStore
        let preference: ContentSyncPreferenceStore
        let url: URL
    }

    private func fixture(
        enabled: Bool? = false,
        policyLock: (any ContentSyncPolicyLock)? = nil,
        defaults: InMemoryDefaultsStore = InMemoryDefaultsStore()
    ) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("conduck-sync-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Conversations.sqlite")
        let memory = SettingsDependencies.inMemory(defaults: defaults)
        let dependencies = SettingsDependencies(
            defaults: memory.defaults, ubiquitous: memory.ubiquitous, secrets: memory.secrets,
            cloudAvailability: memory.cloudAvailability, changes: memory.changes,
            contentSyncPolicyLock: policyLock
        )
        let preference = ContentSyncPreferenceStore(dependencies: dependencies)
        if let enabled { try preference.setEnabled(enabled) }
        let store = ConversationStore(storeURL: url, contentSyncPreferenceStore: preference)
        addTeardownBlock {
            try? await store._unloadForTesting()
            try? FileManager.default.removeItem(at: directory)
        }
        return Fixture(store: store, preference: preference, url: url)
    }

    private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the isolated persistence transition")
                throw ConversationStore.ContentSyncTransitionError.unavailable
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testReopenKeepsConversationsAttachmentsAndHistoryInTheSameStore() async throws {
        let fixture = try fixture()
        let store = fixture.store
        let conversation = try await store.createConversation(backend: "openclaw")
        let payload = Data(repeating: 0x71, count: 300_000)
        let file = AttachmentDraft(mimeType: "text/plain", filename: "Example.txt", data: payload,
                                   thumbnailData: nil, width: 0, height: 0, byteSize: payload.count, sequence: 0)
        let sent = try await store.appendMessage(
            role: "user", text: "Saved before the change", conversationID: conversation.id,
            sourceDevice: "iphone", attachments: [file]
        )
        let firstGeneration = await store._contentSyncGenerationForTesting()

        try fixture.preference.setEnabled(true)
        await store.reconcileContentSyncPreference(forceRetry: true)
        try fixture.preference.setEnabled(false)
        await store.reconcileContentSyncPreference(forceRetry: true)

        let generation = await store._contentSyncGenerationForTesting()
        let conversations = try await store.fetchConversations()
        let messages = try await store.fetchMessages(for: conversation.id)
        let files = try await store.loadLocalAttachmentPayloads(for: sent.id)
        let mounted = try await store._mountedStoresForTesting()
        let history = await store._contentSyncHistoryOptionsForTesting()
        let state = await store.currentContentSyncState()
        XCTAssertGreaterThanOrEqual(generation, firstGeneration + 2)
        XCTAssertEqual(conversations.map(\.id), [conversation.id])
        XCTAssertEqual(messages.map(\.text), ["Saved before the change"])
        XCTAssertEqual(Array(files.values), [payload])
        XCTAssertEqual(mounted.map(\.configuration), ["Core"])
        XCTAssertEqual(mounted.compactMap { $0.url?.resolvingSymlinksInPath() }, [fixture.url.resolvingSymlinksInPath()])
        XCTAssertEqual(history, [true])
        XCTAssertFalse(state.desiredEnabled)
    }

    func testAContextHeldAcrossAwaitsDrainsBeforeReopenAndLatestToggleWins() async throws {
        let fixture = try fixture()
        let conversation = try await fixture.store.createConversation(backend: "openclaw")
        let generation = await fixture.store._contentSyncGenerationForTesting()
        let lease = try await fixture.store.newReadContextLease()
        defer { lease.finish() }
        try fixture.preference.setEnabled(true)
        let transition = Task { await fixture.store.reconcileContentSyncPreference(forceRetry: true) }
        try await waitUntil { await fixture.store._contentSyncTransitionIsRunningForTesting() }
        let beforeRelease = await fixture.store._contentSyncGenerationForTesting()
        XCTAssertEqual(beforeRelease, generation)

        // A later OFF supersedes an ON that has not yet opened a new session.
        try fixture.preference.setEnabled(false)
        let read = Task { try await fixture.store.fetchConversation(id: conversation.id) }
        lease.finish()
        await transition.value
        let saved = try await read.value
        let state = await fixture.store.currentContentSyncState()
        XCTAssertEqual(saved?.id, conversation.id)
        XCTAssertFalse(state.desiredEnabled)
        XCTAssertEqual(state.phase, .off)
    }

    func testOtherProcessLeaseKeepsOffPendingButLocalSavesContinue() async throws {
        let fixture = try fixture(enabled: true)
        try await fixture.store.ensureLoaded()
        let otherMirror = try ContentSyncProcessLease(beside: fixture.url).acquireMirror()
        defer { try? otherMirror.release() }
        try fixture.preference.setEnabled(false)
        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let waiting = await fixture.store.currentContentSyncState()
        XCTAssertEqual(waiting.failure, .anotherProcess)
        let saved = try await fixture.store.createConversation(backend: "openclaw")

        try otherMirror.release()
        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let settled = await fixture.store.currentContentSyncState()
        let retained = try await fixture.store.fetchConversation(id: saved.id)
        XCTAssertEqual(settled.phase, .off)
        XCTAssertEqual(retained?.id, saved.id)
    }

    func testAdmissionRechecksAfterAwaitWhenTransitionHasAlreadyDrained() async throws {
        let fixture = try fixture()
        let saved = try await fixture.store.createConversation(backend: "openclaw")
        let drained = ContentSyncTestGate()
        let release = ContentSyncTestGate()
        let completed = ContentSyncTestGate()
        defer { Task { await release.open() } }
        await fixture.store._setContentSyncDrainedHookForTesting {
            await drained.open()
            await release.wait()
        }
        await fixture.store._setContentSyncAdmissionHookForTesting {
            try? fixture.preference.setEnabled(true)
            Task { await fixture.store.reconcileContentSyncPreference(forceRetry: true) }
            await drained.wait()
        }
        let read = Task {
            let result = try await fixture.store.fetchConversation(id: saved.id)
            await completed.open()
            return result
        }
        try await waitUntil { await drained.isOpen }
        try await Task.sleep(for: .milliseconds(30))
        let completedBeforeRelease = await completed.isOpen
        XCTAssertFalse(completedBeforeRelease, "A drained session may not admit a late context")
        await release.open()
        let retained = try await read.value
        XCTAssertEqual(retained?.id, saved.id)
    }

    func testOlderProjectChatReopensAsADirectChatWithAnUnchangedDestination() async throws {
        let fixture = try fixture()
        let previous = ConversationStore(storeURL: fixture.url)
        let chat = try await previous.createConversation(backend: "hermes")
        let first = try await previous.appendMessage(
            role: "user", text: "Original question", conversationID: chat.id,
            sourceDevice: "phone", status: "failed"
        )
        // Exercise the shipped columns in a real SQLite store. A stale archive
        // flag must neither lock this thread nor convert it to a routed task.
        let context = await previous.newWriteContext()
        try await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "Conversation")
            request.predicate = NSPredicate(format: "id == %@", chat.id as CVarArg)
            let row = try XCTUnwrap(context.fetch(request).first)
            let project = NSEntityDescription.insertNewObject(forEntityName: "WorkDeskProject", into: context)
            let id = UUID()
            project.setValue(id, forKey: "id")
            project.setValue(Date(), forKey: "archivedAt")
            row.setValue(id, forKey: "projectID")
            try context.save()
        }
        try await previous._unloadForTesting()

        let chats = try await fixture.store.fetchConversations()
        XCTAssertEqual(chats.map(\.id), [chat.id])
        XCTAssertEqual(chats.first?.backend, "hermes")
        XCTAssertNil(chats.first?.coordinatorID)
        let accepted = await fixture.store.beginRetry(messageID: first.id)
        XCTAssertTrue(accepted)
        try await fixture.store.updateStatus(messageID: first.id, status: "sent")
        _ = try await fixture.store.appendMessage(
            role: "user", text: "Follow-up", conversationID: chat.id, sourceDevice: "mac"
        )
        let messages = try await fixture.store.fetchMessages(for: chat.id)
        XCTAssertEqual(messages.map(\.text), ["Original question", "Follow-up"])
    }

    func testFailedEnableFallsBackLocallyAndExplicitRetryPreservesRows() async throws {
        let fixture = try fixture()
        let saved = try await fixture.store.createConversation(backend: "openclaw")
        await fixture.store._failNextContentSyncLoadForTesting()
        try fixture.preference.setEnabled(true)
        await fixture.store.reconcileContentSyncPreference()
        let failed = await fixture.store.currentContentSyncState()
        XCTAssertTrue(failed.desiredEnabled)
        XCTAssertEqual(failed.failure, .storage)
        let retained = try await fixture.store.fetchConversation(id: saved.id)
        XCTAssertEqual(retained?.id, saved.id)
        _ = try await fixture.store.appendMessage(
            role: "user", text: "Saved during unavailable sync", conversationID: saved.id,
            sourceDevice: "iphone"
        )

        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let rows = try await fixture.store.fetchMessages(for: saved.id)
        XCTAssertEqual(rows.map(\.text), ["Saved during unavailable sync"])
    }

    func testFailedDisableKeepsOffPreferenceAndCanReopenExistingStore() async throws {
        let fixture = try fixture(enabled: true)
        let saved = try await fixture.store.createConversation(backend: "openclaw")
        await fixture.store._failNextContentSyncLoadForTesting()
        try fixture.preference.setEnabled(false)
        await fixture.store.reconcileContentSyncPreference()
        let failed = await fixture.store.currentContentSyncState()
        XCTAssertFalse(failed.desiredEnabled)
        XCTAssertEqual(failed.failure, .storage)

        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let state = await fixture.store.currentContentSyncState()
        let retained = try await fixture.store.fetchConversation(id: saved.id)
        XCTAssertEqual(state.phase, .off)
        XCTAssertEqual(retained?.id, saved.id)
    }

    func testPolicyReadFailurePreservesKnownChoiceAndDoesNotReopenAsOff() async throws {
        let policyLock = ContentSyncSwitchablePolicyLock()
        let fixture = try fixture(enabled: true, policyLock: policyLock)
        let saved = try await fixture.store.createConversation(backend: "openclaw")
        let generation = await fixture.store._contentSyncGenerationForTesting()
        let existingLease = try await fixture.store.newReadContextLease()
        defer { existingLease.finish() }
        policyLock.setAvailable(false)
        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let uncertain = await fixture.store.currentContentSyncState()
        let unchangedGeneration = await fixture.store._contentSyncGenerationForTesting()
        XCTAssertTrue(uncertain.desiredEnabled)
        XCTAssertEqual(uncertain.failure, .policyUnavailable)
        XCTAssertEqual(unchangedGeneration, generation)
        // The existing container is physically local. Policy uncertainty must
        // neither reopen it nor lock the person out of their saved content,
        // even while another local context remains admitted.
        let localLease = try await fixture.store.newReadContextLease()
        localLease.finish()
        _ = try await fixture.store.appendMessage(
            role: "user", text: "Local save while the preference is unreadable",
            conversationID: saved.id, sourceDevice: "iphone"
        )
        existingLease.finish()

        policyLock.setAvailable(true)
        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let finalGeneration = await fixture.store._contentSyncGenerationForTesting()
        let retained = try await fixture.store.fetchConversation(id: saved.id)
        XCTAssertEqual(finalGeneration, generation)
        XCTAssertEqual(retained?.id, saved.id)
    }

    func testColdUnreadablePolicyOpensExistingLocalStoreAndPreservesSavesThroughRecovery() async throws {
        let policyLock = ContentSyncSwitchablePolicyLock()
        let fixture = try fixture(enabled: true, policyLock: policyLock)

        // Seed the same file before this preference-owning instance has ever
        // loaded it, matching an upgrade of an installed library.
        let previous = ConversationStore(storeURL: fixture.url)
        let conversation = try await previous.createConversation(backend: "openclaw")
        _ = try await previous.appendMessage(
            role: "user", text: "Existing conversation", conversationID: conversation.id,
            sourceDevice: "mac"
        )
        try await previous._unloadForTesting()

        policyLock.setAvailable(false)
        async let loadedConversations = fixture.store.fetchConversations()
        async let loadedMessages = fixture.store.fetchMessages(for: conversation.id)
        let (conversations, messages) = try await (loadedConversations, loadedMessages)
        let mounted = try await fixture.store._mountedStoresForTesting()
        let waiting = await fixture.store.currentContentSyncState()
        let coldGeneration = await fixture.store._contentSyncGenerationForTesting()
        XCTAssertEqual(conversations.map(\.id), [conversation.id])
        XCTAssertEqual(messages.map(\.text), ["Existing conversation"])
        XCTAssertEqual(mounted.compactMap { $0.url?.resolvingSymlinksInPath() }, [fixture.url.resolvingSymlinksInPath()])
        XCTAssertEqual(waiting.failure, .policyUnavailable)
        XCTAssertNotEqual(waiting.phase, .off, "An unreadable preference is not an applied OFF")
        XCTAssertEqual(coldGeneration, 1, "Concurrent callers share the one local fallback load")

        _ = try await fixture.store.appendMessage(
            role: "user", text: "Saved while sync settings are unavailable",
            conversationID: conversation.id, sourceDevice: "mac"
        )
        let writtenMessages = try await fixture.store.fetchMessages(for: conversation.id)
        XCTAssertEqual(writtenMessages.count, 2)

        policyLock.setAvailable(true)
        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let recovered = await fixture.store.currentContentSyncState()
        let retainedMessages = try await fixture.store.fetchMessages(for: conversation.id)
        XCTAssertTrue(recovered.desiredEnabled)
        XCTAssertNotEqual(recovered.failure, .policyUnavailable)
        XCTAssertEqual(retainedMessages.map(\.id), writtenMessages.map(\.id))
    }

    func testRealPolicyFileAndFailedDefaultsFlushPreserveExistingStoreAndDurableOff() async throws {
        let policyDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("conduck-policy-integration-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: policyDirectory) }
        let fixture = try fixture(
            enabled: nil,
            policyLock: ContentSyncPolicyFile(directoryURL: policyDirectory),
            defaults: InMemoryDefaultsStore(synchronizationSucceeds: false)
        )
        let previous = ConversationStore(storeURL: fixture.url)
        let conversation = try await previous.createConversation(backend: "openclaw")
        _ = try await previous.appendMessage(
            role: "user", text: "Before the update", conversationID: conversation.id, sourceDevice: "mac"
        )
        try await previous._unloadForTesting()

        XCTAssertTrue(try fixture.preference.readEnabled())
        XCTAssertNil(fixture.preference.currentPreference(), "Reading default ON must not author a choice")
        let loaded = try await fixture.store.fetchConversation(id: conversation.id)
        XCTAssertEqual(loaded?.id, conversation.id)

        let off = try fixture.preference.setEnabled(false)
        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let afterOff = await fixture.store.currentContentSyncState()
        XCTAssertEqual(afterOff.phase, .off)
        _ = try await fixture.store.appendMessage(
            role: "user", text: "After turning sync off", conversationID: conversation.id, sourceDevice: "mac"
        )
        try await fixture.store._unloadForTesting()

        // Neither defaults nor KVS is shared with the first preference object.
        // The production file adapter is the only path by which OFF can arrive.
        let independent = SettingsDependencies.inMemory(
            defaults: InMemoryDefaultsStore(synchronizationSucceeds: false)
        )
        let reopenedPreferences = ContentSyncPreferenceStore(dependencies: SettingsDependencies(
            defaults: independent.defaults, ubiquitous: independent.ubiquitous, secrets: independent.secrets,
            cloudAvailability: independent.cloudAvailability, changes: independent.changes,
            contentSyncPolicyLock: ContentSyncPolicyFile(directoryURL: policyDirectory)
        ))
        XCTAssertEqual(reopenedPreferences.currentPreference(), off)
        let reopened = ConversationStore(storeURL: fixture.url, contentSyncPreferenceStore: reopenedPreferences)
        addTeardownBlock {
            try? await reopened._unloadForTesting()
        }
        let messages = try await reopened.fetchMessages(for: conversation.id)
        let mounted = try await reopened._mountedStoresForTesting()
        let state = await reopened.currentContentSyncState()
        XCTAssertEqual(messages.map(\.text), ["Before the update", "After turning sync off"])
        XCTAssertEqual(state.phase, .off)
        XCTAssertEqual(mounted.compactMap { $0.url?.resolvingSymlinksInPath() }, [fixture.url.resolvingSymlinksInPath()])
    }

    func testUnregisterFailureAfterDetachStillRemountsWhenSyncIsReenabled() async throws {
        let fixture = try fixture(enabled: true)
        let saved = try await fixture.store.createConversation(backend: "openclaw")
        let lease = ContentSyncProcessLease(beside: fixture.url)
        let hold = try lease.acquireMirror()
        await fixture.store._setMirrorLeaseForTesting(hold)
        let marker = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: lease.registrationsURL, includingPropertiesForKeys: nil
        ).first)
        // Make unlink fail after the persistent stores have been removed.
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        try fixture.preference.setEnabled(false)
        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let failed = await fixture.store.currentContentSyncState()
        XCTAssertEqual(failed.failure, .storage)

        try FileManager.default.removeItem(at: marker)
        try Data().write(to: marker)
        try fixture.preference.setEnabled(true)
        await fixture.store.reconcileContentSyncPreference(forceRetry: true)
        let mounted = try await fixture.store._mountedStoresForTesting()
        let retained = try await fixture.store.fetchConversation(id: saved.id)
        XCTAssertEqual(mounted.map(\.configuration), ["Core"])
        XCTAssertEqual(retained?.id, saved.id)
    }

    func testMirrorRegistrationKeepsOffPendingUntilEveryHolderReleases() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("conduck-sync-lock-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = ContentSyncProcessLease(beside: directory.appendingPathComponent("Conversations.sqlite"))
        let first = try lock.acquireMirror()
        let second = try lock.acquireMirror()
        defer { try? first.release(); try? second.release() }
        XCTAssertThrowsError(try lock.confirmNoMirrors())
        try first.release()
        XCTAssertThrowsError(try lock.confirmNoMirrors())
        try second.release()
        XCTAssertNoThrow(try lock.confirmNoMirrors())
        let replacement = try lock.acquireMirror()
        try replacement.release()
        XCTAssertNoThrow(try lock.confirmNoMirrors())
    }
}

private actor ContentSyncTestGate {
    private(set) var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private nonisolated final class ContentSyncSwitchablePolicyLock: ContentSyncPolicyLock, @unchecked Sendable {
    private let state = NSLock()
    private var available = true
    func setAvailable(_ value: Bool) { state.withLock { available = value } }
    func lock() -> Bool { state.withLock { available } }
    func unlock() {}
}
