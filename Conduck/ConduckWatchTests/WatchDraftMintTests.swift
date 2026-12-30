// SPDX-License-Identifier: Apache-2.0

// Conduck — lazy draft-mint contract tests (guardrails 1/2: a `.new` capture
// mints NOTHING until the first non-empty transcript; cancel / empty
// transcript leave ZERO orphan conversations in the CloudKit-synced store;
// the one-shot Ask hint binds the mint to the CAPTURE-TIME gateway choice
// and survives a parallel bound send untouched).
//
// ALSO the draft-ADOPTION contract: a mint is stamped with the capture request
// that owns it and that record outlives the live pin, so a draft suspended
// across its own mint can still identify its conversation afterwards — and a
// mint owned by nobody (a deferred drain replaying an older capture) can never
// be adopted by whatever draft happens to be on screen.
//
// The hops run against an injected in-memory store + never-configured custom
// refs, so every path stops at the not-configured gate AFTER the resolver —
// the mint mechanics execute with zero network. Shared App-Group state (Ask
// hint, quick-capture pointer, in-flight markers) is wiped per test; iCloud
// KVS untouched (unsigned test host → inert store).

import XCTest
@testable import ConduckWatch_Watch_App

@MainActor
final class WatchDraftMintTests: XCTestCase {

    private var store: ConversationStore!
    private var service: WatchRecordingService!

    override func setUp() async throws {
        try await super.setUp()
        wipeSharedState()
        store = ConversationStore(inMemory: true)
        service = WatchRecordingService()
        service.store = store
    }

    override func tearDown() async throws {
        wipeSharedState()
        store = nil
        service = nil
        try await super.tearDown()
    }

    private func wipeSharedState() {
        let appGroup = TestStores.defaults
        appGroup.removeObject(forKey: "watch.inFlight.conversationID")
        appGroup.removeObject(forKey: "watch.inFlight.startedAt")
        appGroup.removeObject(forKey: "watch.inFlight.turnID")
        WatchSettingsReader.shared.clearPendingInAppNewConversationBackend()
        WatchSettingsReader.shared.clearActiveConversation()
        AutoSpeakMailbox.shared.clear()
    }

    func testInterruptedCoordinatorQuestionCannotOverwriteTheNextPressOrReopenAfterDismissal() {
        let display = CoordinatorWatchResult()
        let previous = display.begin()
        let question = CoordinatorShortcutCard(.ask(["Beacon", "Cedar"]))
        XCTAssertTrue(display.show(question, for: previous))
        let replacement = display.begin()
        let cancelled = CoordinatorShortcutCard(.cancelled)
        XCTAssertTrue(display.show(cancelled, for: replacement))
        XCTAssertFalse(display.show(question, for: previous))
        XCTAssertEqual(display.card?.title, cancelled.title)
        display.close()
        XCTAssertFalse(display.show(question, for: replacement))
        XCTAssertNil(display.card)
    }

    func testNonEmptyTranscriptMintsExactlyOneConversationOnCapturedRef() async throws {
        // The CAPTURED ref (the Ask hint) deliberately differs from the live
        // default — the mint must bind to the capture-time choice.
        let capturedRef = "custom_\(UUID().uuidString)"
        WatchSettingsReader.shared.setPendingInAppNewConversationBackend(capturedRef)

        await service.startConverseHop(transcript: "hello wrist")

        let conversations = try await store.fetchConversations()
        XCTAssertEqual(conversations.count, 1,
                       "Exactly one conversation minted at the first non-empty transcript.")
        XCTAssertEqual(conversations.first?.backend, capturedRef,
                       "The draft must bind to the CAPTURED ref, not the live default.")
        XCTAssertEqual(service.inFlightConversationID, conversations.first?.id,
                       "mintedConversationID must publish so the draft shell adopts the real id.")
        XCTAssertEqual(WatchSettingsReader.shared.resolveActiveConversationID(), conversations.first?.id,
                       "The Ask-mint branch stamps the quick-capture pointer.")
        // Never-configured ref → the hop surfaces not-configured AFTER the
        // mint (zero network); the mint mechanics above hold regardless.
        guard case .error = service.state else {
            return XCTFail("An unconfigured captured ref must surface the not-configured error.")
        }
    }

    func testEmptyTranscriptLeavesZeroOrphans() async throws {
        WatchSettingsReader.shared.setPendingInAppNewConversationBackend("custom_\(UUID().uuidString)")

        await service.startConverseHop(transcript: "  \n ")

        let conversations = try await store.fetchConversations()
        XCTAssertEqual(conversations.count, 0,
                       "An empty transcript must mint nothing (guardrail 1/2 — no orphan in the synced store).")
        XCTAssertEqual(service.captureMintCount, 0,
                       "A discard must never read as a mint — the counter is a draft's cue to look for its id.")
        XCTAssertNil(service.lastMintOutcome)
        XCTAssertNil(WatchSettingsReader.shared.consumePendingInAppNewConversationBackend(),
                     "The empty-transcript reset drops the one-shot hint.")
        XCTAssertEqual(service.state, .idle)
        XCTAssertNil(service.inFlightConversationID)
    }

    func testCancelLeavesZeroOrphansAndNoStaleHint() async throws {
        WatchSettingsReader.shared.setPendingInAppNewConversationBackend("custom_\(UUID().uuidString)")

        service.cancelRecording()

        let conversations = try await store.fetchConversations()
        XCTAssertEqual(conversations.count, 0,
                       "Cancel before any transcript mints nothing (lazy mint — no delete-on-exit needed).")
        XCTAssertNil(WatchSettingsReader.shared.consumePendingInAppNewConversationBackend(),
                     "Cancel must clear the pending hint — a later headless trigger must never consume it.")
        XCTAssertEqual(service.state, .idle)
    }

    func testAskHintSurvivesParallelBoundSend() async throws {
        let hintRef = "custom_\(UUID().uuidString)"
        let bound = try await store.createConversation(backend: "custom_\(UUID().uuidString)")
        WatchSettingsReader.shared.setPendingInAppNewConversationBackend(hintRef)

        // The bound ref is never configured, so the hop errors at the config
        // gate — AFTER the resolver's bound branch, which must NOT consume
        // the always-new flow's hint ("CRITICAL: do NOT consume" contract).
        let sent = await service.sendTypedText("follow-up", into: bound.id)

        XCTAssertTrue(sent)
        XCTAssertEqual(WatchSettingsReader.shared.consumePendingInAppNewConversationBackend(), hintRef,
                       "The bound resolver branch must leave the Ask hint untouched.")
        let conversations = try await store.fetchConversations()
        XCTAssertEqual(conversations.count, 1, "A bound send mints nothing new.")
    }

    // MARK: - Draft adoption (mint outcome)

    func testMintOutcomeCarriesTheOwningRequestID() async throws {
        let request = UUID()
        WatchSettingsReader.shared.setPendingInAppNewConversationBackend("custom_\(UUID().uuidString)")
        // Arms the mic and takes ownership of the turn; the hop below then
        // mints under that ownership.
        service.startCapture(boundTo: .new(backendRef: "ignored"), requestID: request)

        await service.startConverseHop(transcript: "hello wrist")

        let mintedRows = try await store.fetchConversations()
        let minted = try XCTUnwrap(mintedRows.first?.id)
        XCTAssertEqual(service.captureMintCount, 1)
        XCTAssertEqual(service.lastMintOutcome,
                       WatchCaptureMintOutcome(requestID: request, conversationID: minted),
                       "The mint must be stamped with the request that owns it — adoption is a match, not a read.")

        // Tear the armed machine down before its permission Task advances.
        service.cancelRecording()
    }

    func testMintOutcomeSurvivesTheTerminalClearThatWipesThePin() async throws {
        let request = UUID()
        WatchSettingsReader.shared.setPendingInAppNewConversationBackend("custom_\(UUID().uuidString)")
        service.startCapture(boundTo: .new(backendRef: "ignored"), requestID: request)
        await service.startConverseHop(transcript: "hello wrist")
        let mintedRows = try await store.fetchConversations()
        let minted = try XCTUnwrap(mintedRows.first?.id)

        // `dismissError()` runs the same terminal-clear block the reply path
        // reaches through `clearInFlight()` — the boundary that wipes the pin.
        // It is used here because it is the one such boundary a test can reach
        // without a live converse hop.
        service.dismissError()

        XCTAssertNil(service.inFlightConversationID,
                     "The live pin is transient by design — this is the state a suspended draft resumes into.")
        XCTAssertEqual(service.lastMintOutcome?.conversationID, minted,
                       "The OUTCOME must outlive the pin, or a draft that missed the window can never find its thread.")
        XCTAssertEqual(service.lastMintOutcome?.requestID, request)
    }

    func testDeferredMintIsOwnedByNobodyAndRecordsNoOutcome() async throws {
        // A LIVE capture request holds the machine — the state a mounted draft
        // is in. The deferred drain must still own nothing: a claim-nil reset
        // can hand the machine over without passing a terminal boundary, so the
        // hop clears the request itself rather than trusting its caller.
        service.startCapture(boundTo: .new(backendRef: "ignored"), requestID: UUID())
        service.cancelRecording()
        // A deferred relay drain replays a capture taken earlier: it sets the
        // pin directly and never calls `startCapture`, so nothing owns it.
        await service.startDeferredConverseHop(transcript: "an older ask", boundTo: nil)

        let conversations = try await store.fetchConversations()
        XCTAssertEqual(conversations.count, 1, "The deferred hop still mints (it has a transcript to send).")
        XCTAssertEqual(service.captureMintCount, 1)
        XCTAssertNil(service.lastMintOutcome,
                     "An unowned mint must be adoptable by NO draft — otherwise a draft waiting on its own turn "
                     + "would show the user a conversation belonging to an older, unrelated one.")
    }

    func testDeferredMintIsUnownedEvenWhenARequestStillHoldsTheMachine() async throws {
        // The claim-nil "superseded" resets hand the machine over WITHOUT
        // passing a terminal boundary, so a draft's request can still be
        // latched when the deferred hop runs. Its mint must remain unadoptable
        // — otherwise that draft opens an older turn's conversation.
        let draftRequest = UUID()
        service.startCapture(boundTo: .new(backendRef: "ignored"), requestID: draftRequest)

        await service.startDeferredConverseHop(transcript: "an older ask", boundTo: nil)

        let conversations = try await store.fetchConversations()
        XCTAssertEqual(conversations.count, 1)
        XCTAssertNil(service.lastMintOutcome,
                     "A deferred hop must never stamp its mint with a draft's request id.")
    }

    // Coordinator receives its own phone-confirmed recipient. Its next step
    // must not depend on the currently active thread or an ordinary Ask hint.
    private func coordinatorFixture(pro: Bool = true) throws -> (WatchSettingsReader, CoordinatorVoiceOption) {
        let reader = WatchSettingsReader(dependencies: .inMemory(),
                                         proAccess: { ProAccessSnapshot(hasProAccess: pro) })
        let url = try XCTUnwrap(URL(string: "https://office.example.invalid"))
        reader.updateRemoteAgent(backend: .hermes, url: url, fingerprint: nil, authScheme: .none,
                                 sessionID: nil, timestamp: 1)
        let recipient = try XCTUnwrap(CoordinatorVoiceOption(
            ref: "hermes", name: "Office", url: url, token: nil, authScheme: .none, model: nil, cert: nil
        ))
        return (reader, recipient)
    }

    func testCoordinatorConfirmationStartsOneBoundChatWithoutRetargetingQuickCapture() async throws {
        let (reader, recipient) = try coordinatorFixture()
        let previous = try await store.createConversation(backend: "openclaw")
        WatchSettingsReader.shared.recordActiveConversation(previous.id)
        let draft = "Check the office server."
        var submissions = 0
        let newID = try await service.sendCoordinatorDraft(draft, to: recipient, settings: reader) { delivery in
            submissions += 1
            XCTAssertTrue(delivery.canDispatch())
            XCTAssertEqual(delivery.recipient.ref, "hermes")
            XCTAssertEqual(delivery.text, draft)
            XCTAssertEqual(delivery.inputMode, .voice)
            XCTAssertTrue(delivery.history.turns.isEmpty)
            let turns = try await self.store.fetchMessages(for: delivery.conversationID)
            XCTAssertEqual(turns.map(\.id), [delivery.messageID])
            XCTAssertEqual(turns.first?.text, draft)
            XCTAssertEqual(turns.first?.status, "sending")
            // A second press cannot take ownership while the first is being enqueued.
            do {
                _ = try await self.service.sendCoordinatorDraft(draft, to: recipient, settings: reader) { _ in
                    XCTFail("A busy wrist must not submit twice.")
                }
                XCTFail("A busy wrist must refuse the second confirmation.")
            } catch AppError.remoteAgentNotConfigured {}
        }
        XCTAssertEqual(submissions, 1)
        XCTAssertNotEqual(newID, previous.id)
        let chats = try await store.fetchConversations()
        XCTAssertEqual(chats.count, 2)
        XCTAssertEqual(chats.first(where: { $0.id == newID })?.backend, "hermes")
        XCTAssertEqual(chats.first(where: { $0.id == newID })?.coordinatorID, ConversationRecord.coordinatorHomeID)
        XCTAssertEqual(service.inFlightConversationID, newID)
        XCTAssertEqual(WatchSettingsReader.shared.resolveActiveConversationID(), previous.id)
    }

    private func answeredTask(
        _ recipient: CoordinatorVoiceOption, group: UUID? = ConversationRecord.coordinatorHomeID, backend: String = "hermes",
        question: String = "Check office disk usage.", answer: String = "Disk usage is 87%."
    ) async throws -> CoordinatorTaskRef {
        let id = UUID()
        let seal = CoordinatorTasks.seal(id: id, destination: recipient.destination)
        let row = try await store.createConversation(id: id, backend: backend,
                                                     coordinatorID: group, coordinatorSeal: group == nil ? nil : seal)
        _ = try await store.appendMessage(role: "user", text: question, conversationID: row.id,
                                          sourceDevice: "watch-voice", status: "sent")
        let reply = try await store.appendMessage(role: "agent", text: answer, conversationID: row.id,
                                                  sourceDevice: "watch-voice")
        return CoordinatorTaskRef(conversationID: row.id, tailID: reply.id, seal: seal)
    }

    func testCoordinatorResumesOnlySelectedTaskWithExactHistoryAndLeavesOrdinaryPointerAlone() async throws {
        let (reader, recipient) = try coordinatorFixture()
        let target = try await answeredTask(recipient)
        let sibling = try await answeredTask(recipient, question: "Any mail?", answer: "Three invoices.")
        let direct = try await answeredTask(recipient, group: nil, question: "Dinner?", answer: "Tuesday.")
        WatchSettingsReader.shared.recordActiveConversation(direct.conversationID)
        let id = try await service.sendCoordinatorDraft(
            "And yesterday?", to: recipient, resuming: target, fromComposer: true, settings: reader
        ) { delivery in
            let current = await delivery.isCurrent()
            XCTAssertTrue(current)
            XCTAssertEqual(delivery.conversationID, target.conversationID)
            XCTAssertEqual(delivery.inputMode, .text)
            XCTAssertEqual(delivery.history.turns.map(\.role), ["user", "assistant"])
            XCTAssertEqual(delivery.history.turns.map(\.content), ["Check office disk usage.", "Disk usage is 87%."])
            XCTAssertEqual(delivery.text, "And yesterday?")
        }
        XCTAssertEqual(id, target.conversationID)
        XCTAssertEqual(service.inFlightConversationID, target.conversationID)
        XCTAssertEqual(WatchSettingsReader.shared.resolveActiveConversationID(), direct.conversationID)
        let siblingMessages = try await store.fetchMessages(for: sibling.conversationID)
        XCTAssertEqual(siblingMessages.count, 2)
        let messages = try await store.fetchMessages(for: target.conversationID)
        XCTAssertEqual(messages.map(\.text), ["Check office disk usage.", "Disk usage is 87%.", "And yesterday?"])
        XCTAssertEqual(messages.last?.sourceDevice, "watch-text")
        let tasks = try await store.fetchCoordinatorConversations()
        XCTAssertEqual(Set(tasks.map(\.id)), Set([target.conversationID, sibling.conversationID]))
    }

    func testCoordinatorCannotReplayHistoryAfterAValidNewServerReplacesTheOldOne() async throws {
        let (reader, recipient) = try coordinatorFixture()
        let task = try await answeredTask(recipient)
        let url = try XCTUnwrap(URL(string: "https://replacement.example.invalid"))
        reader.updateRemoteAgent(backend: .hermes, url: url, fingerprint: nil, authScheme: .none,
                                 sessionID: nil, timestamp: 2)
        let replacement = try XCTUnwrap(CoordinatorVoiceOption(
            ref: recipient.ref, name: recipient.name, url: url, token: nil, authScheme: .none, model: nil, cert: nil
        ))
        XCTAssertNotNil(reader.coordinatorConfig(for: replacement))
        do {
            _ = try await service.sendCoordinatorDraft(
                "And yesterday?", to: replacement, resuming: task, settings: reader
            ) { _ in XCTFail("The same ref and alias are insufficient to share the old history.") }
            XCTFail("The task belongs to the previous server.")
        } catch CoordinatorVoiceProblem.changed {}
        let rows = try await store.fetchMessages(for: task.conversationID)
        XCTAssertEqual(rows.map(\.role), ["user", "agent"])
        XCTAssertEqual(service.state, .idle)
    }

    func testOpeningATaskDirectlyCannotBypassItsOriginalDestinationAfterAssembly() async throws {
        let (reader, recipient) = try coordinatorFixture()
        let task = try await answeredTask(recipient)
        let stored = try await store.fetchConversation(id: task.conversationID)
        let row = try XCTUnwrap(stored)
        let direct = try await store.createConversation(backend: recipient.ref)
        let incomplete = try await store.createConversation(
            backend: recipient.ref, coordinatorID: ConversationRecord.coordinatorHomeID
        )
        XCTAssertNotNil(reader.directConfig(for: row))
        XCTAssertNil(reader.directConfig(for: incomplete), "Partial sync cannot authorize a send.")
        XCTAssertNil(CoordinatorWatchAction.directGate(for: direct, store: store, settings: reader))
        let gate = try XCTUnwrap(CoordinatorWatchAction.directGate(for: row, store: store, settings: reader))
        let matched = await gate()
        XCTAssertTrue(matched)
        let replacement = try XCTUnwrap(URL(string: "https://replacement.example.invalid"))
        reader.updateRemoteAgent(backend: .hermes, url: replacement, fingerprint: nil, authScheme: .none,
                                 sessionID: nil, timestamp: 2)
        XCTAssertEqual(reader.directConfig(for: direct)?.url, replacement)
        XCTAssertNil(reader.directConfig(for: row), "The reconfigured slot cannot receive a prior task.")
        let changed = await gate()
        XCTAssertFalse(changed, "An already assembled request must be refused at the last gate too.")
    }

    func testCoordinatorOnlyStagesTheMatchingVoiceReplyOnceWhenReadAloudIsOn() async throws {
        let (reader, recipient) = try coordinatorFixture()
        let key = Constants.watchReadRepliesAloudKey
        let oldPreference = TestStores.defaults.object(forKey: key)
        defer {
            if let oldPreference { TestStores.defaults.set(oldPreference, forKey: key) }
            else { TestStores.defaults.removeObject(forKey: key) }
        }
        let mailbox = AutoSpeakMailbox.shared
        for (composer, enabled) in [(true, true), (false, false), (false, true)] {
            WatchSettingsReader.shared.cacheReadRepliesAloud(enabled)
            let task = try await answeredTask(recipient)
            let id = try await service.sendCoordinatorDraft(
                "And yesterday?", to: recipient, resuming: task, fromComposer: composer, settings: reader
            ) { _ in }
            let lateSibling = UUID()
            service.handleBackgroundReply("Other topic", conversationID: lateSibling, messageID: UUID())
            XCTAssertNil(mailbox.pending)
            XCTAssertEqual(service.inFlightConversationID, id)
            let answerID = UUID()
            service.handleBackgroundReply("81% yesterday.", conversationID: id, messageID: answerID)
            if !composer && enabled {
                XCTAssertEqual(mailbox.pending?.messageID, answerID)
                XCTAssertEqual(mailbox.pending?.text, "81% yesterday.")
                XCTAssertFalse(mailbox.consume(matching: lateSibling))
                XCTAssertTrue(mailbox.consume(matching: id))
                XCTAssertFalse(mailbox.consume(matching: id))
            } else {
                XCTAssertNil(mailbox.pending)
            }
            XCTAssertEqual(service.state, .idle)
        }
    }

    func testCoordinatorRefusesCrossGroupStaleAndMissingTasksWithoutEnteringTheUploader() async throws {
        let (reader, recipient) = try coordinatorFixture()
        let direct = try await answeredTask(recipient, group: nil)
        let otherGroup = try await answeredTask(recipient, group: UUID())
        let otherGateway = try await answeredTask(recipient, backend: "openclaw")
        let busy = try await answeredTask(recipient)
        _ = try await store.appendMessage(role: "user", text: "Newer", conversationID: busy.conversationID,
                                          sourceDevice: "iphone", status: "sending")
        let removed = try await answeredTask(recipient)
        try await store.deleteConversation(id: removed.conversationID)
        let before = try await store.fetchConversations()
        for task in [direct, otherGroup, otherGateway, busy, removed] {
            do {
                _ = try await service.sendCoordinatorDraft(
                    "And yesterday?", to: recipient, resuming: task, settings: reader
                ) { _ in XCTFail("No upload expected.") }
                XCTFail("The reviewed task is unavailable.")
            } catch CoordinatorVoiceProblem.changed {}
            XCTAssertEqual(service.state, .idle)
            XCTAssertNil(service.inFlightConversationID)
        }
        let after = try await store.fetchConversations()
        XCTAssertEqual(Set(before.map(\.id)), Set(after.map(\.id)))
    }

    func testCoordinatorCompetingTurnAfterAssemblyClosesOnlyTheReviewedDelivery() async throws {
        let (reader, recipient) = try coordinatorFixture()
        let target = try await answeredTask(recipient)
        do {
            _ = try await service.sendCoordinatorDraft(
                "And yesterday?", to: recipient, resuming: target, settings: reader
            ) { delivery in
                _ = try await self.store.appendMessage(role: "user", text: "Concurrent turn",
                    conversationID: target.conversationID, sourceDevice: "iphone", status: "sending")
                let accepted = await delivery.isCurrent()
                XCTAssertFalse(accepted)
                throw AppError.remoteAgentNotConfigured
            }
            XCTFail("Concurrent history invalidates the prepared request.")
        } catch AppError.remoteAgentNotConfigured {}
        let turns = try await store.fetchMessages(for: target.conversationID)
        XCTAssertEqual(turns.suffix(2).map(\.status), ["failed", "sending"])
        XCTAssertEqual(service.state, .idle)
    }

    func testCoordinatorCannotBorrowAnAskHintOrSendWithAnExpiredEntitlement() async throws {
        let (reader, recipient) = try coordinatorFixture()
        let (expired, _) = try coordinatorFixture(pro: false)
        reader.setPendingInAppNewConversationBackend("openclaw")
        for settings in [reader, expired] {
            do {
                _ = try await service.sendCoordinatorDraft("Check logs.", to: recipient, settings: settings) { _ in
                    XCTFail("No upload expected.")
                }
                XCTFail("An ordinary Ask or absent local entitlement must block admission.")
            } catch AppError.remoteAgentNotConfigured {}
        }
        XCTAssertEqual(reader.peekPendingInAppNewConversationBackend(), "openclaw")
        let chats = try await store.fetchConversations()
        XCTAssertTrue(chats.isEmpty)
    }

    func testCoordinatorRefusesRepointedSlotBeforeMintAndAfterSaving() async throws {
        let (reader, recipient) = try coordinatorFixture()
        let changed = try XCTUnwrap(URL(string: "https://other.example.invalid"))
        do {
            _ = try await service.sendCoordinatorDraft("Check logs.", to: recipient, settings: reader) { delivery in
                XCTAssertTrue(delivery.canDispatch())
                reader.updateRemoteAgent(backend: .hermes, url: changed, fingerprint: nil,
                                         authScheme: .none, sessionID: nil, timestamp: 2)
                XCTAssertFalse(delivery.canDispatch(), "The last pre-POST check must reject a replacement.")
                throw AppError.remoteAgentNotConfigured
            }
            XCTFail("A changed connection cannot be sent to.")
        } catch AppError.remoteAgentNotConfigured {}
        XCTAssertEqual(service.state, .idle)
        do {
            _ = try await service.sendCoordinatorDraft("Check logs.", to: recipient, settings: reader) { _ in
                XCTFail("A stale recipient reached the uploader.")
            }
            XCTFail("The stale option must be rejected before mint.")
        } catch AppError.remoteAgentNotConfigured {}
        let chats = try await store.fetchConversations()
        XCTAssertEqual(chats.count, 1)
        let id = try XCTUnwrap(chats.first?.id)
        let turns = try await store.fetchMessages(for: id)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns.first?.status, "failed")
    }
}
