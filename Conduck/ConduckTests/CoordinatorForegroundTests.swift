// SPDX-License-Identifier: Apache-2.0

// Drive foreground target selection, local acceptance and final validation
// against isolated stores. Use a URLProtocol fixture at the gateway boundary.
// No app state, role text or conversation leaves the test process.

import XCTest
@testable import Conduck

@MainActor
final class CoordinatorForegroundTests: XCTestCase {
    @MainActor private final class DraftOwner {
        var current = true
    }

    private let group = UUID()
    private let store = ConversationStore(inMemory: true)
    private let settings = SettingsManager(
        dependencies: .inMemory(), proAccess: { ProAccessSnapshot(hasProAccess: true) }
    )
    private let office = RemoteAgentRef.builtin(.openclaw)
    private let home = RemoteAgentRef.builtin(.hermes)

    private func fixture() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func configured() async throws -> CoordinatorRoster {
        await settings.setCoordinatorEnabled(true)
        try await settings.setRemoteAgentToken("example-decisions", for: RemoteAgentRef.builtin(.openrouter))
        for ref in [office, home] {
            await settings.setRemoteAgentURL(URL(string: "https://gateway.example.test")!, for: ref)
            await settings.setRemoteAgentAuthScheme(.none, for: ref)
            await settings.setCoordinatorProfile(CoordinatorProfile(
                included: true, capabilities: [ref == office ? .code : .household]
            ), for: ref)
        }
        let roster = await settings.coordinatorRoster()
        XCTAssertNil(roster.issue)
        return roster
    }

    private func simulate(
        _ text: String, reply: String, to recipient: CoordinatorCandidate,
        roster: CoordinatorRoster, resuming task: CoordinatorTaskRef? = nil,
        expectedPrior: [String] = []
    ) async throws -> CoordinatorTaskRef {
        let session = fixture()
        let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": reply]]]])
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            return (response, data)
        }
        defer {
            session.invalidateAndCancel()
            MockURLProtocol.requestHandler = nil
        }
        var targetID: UUID?
        let accepted = await CoordinatorDispatch.withTarget(
            text: text, in: group, task: task, to: recipient, roster: roster,
            settings: settings, store: store, isCurrent: { true }
        ) { review in
            let id = review.conversationID
            guard await review.canAppend(text, in: id, to: recipient.snapshot) else { return false }
            do {
                let user = try await store.appendMessage(
                    role: "user", text: text, conversationID: id, sourceDevice: "iphone",
                    status: "sending", coordinatorGuard: review.appendGuard
                )
                let history = try await ConversationHistoryAssembler.assemble(
                    conversationID: id, excludingUserMessageID: user.id,
                    excludingNewUserText: text, boundRef: nil, store: store
                )
                XCTAssertFalse(review.acceptsHistory(nil))
                XCTAssertTrue(review.acceptsHistory(history))
                XCTAssertEqual(history.turns.map(\.content), expectedPrior.map { ConverseRequest.Content.text($0) })
                let result = try await RemoteAgentClient(isGatewayActive: { _ in true }).send(
                    backend: recipient.snapshot.backend, ref: recipient.ref, url: recipient.snapshot.url,
                    token: "", authScheme: .none, priorTurns: history.turns,
                    newUserText: text, fileServerReady: false,
                    validateReviewedDestination: { await review.canDispatch(afterAppending: user.id) },
                    transport: .unevaluated(session: session)
                )
                XCTAssertEqual(result.text, reply)
                _ = try await store.completeAgentTurn(
                    userMessageID: user.id, userStatus: "sent", agentText: result.text,
                    conversationID: id, sourceDevice: "iphone"
                )
                targetID = id
                return true
            } catch {
                XCTFail("Could not save an isolated turn.")
                return false
            }
        }
        XCTAssertTrue(accepted)
        let context = try await CoordinatorTasks.context(in: group, store: store)
        return try XCTUnwrap(context.tasks.first { $0.ref.conversationID == targetID }?.ref)
    }

    func testInterleavedTasksSendOnlyTheChosenHistoryAndKeepQuickCaptureSeparate() async throws {
        let roster = try await configured()
        let scout = try XCTUnwrap(roster.eligible.first { $0.ref == office })
        let pi = try XCTUnwrap(roster.eligible.first { $0.ref == home })
        let direct = try await store.createConversation(backend: home.rawString)
        await settings.recordActiveConversation(direct.id)
        let first = try await simulate("Check disk usage", reply: "87%", to: scout, roster: roster)
        let second = try await simulate("Check CPU", reply: "24%", to: scout, roster: roster)
        let third = try await simulate("What's on the list?", reply: "Milk", to: pi, roster: roster)
        let resumed = try await simulate("And yesterday?", reply: "81%", to: scout, roster: roster,
                                         resuming: first, expectedPrior: ["Check disk usage", "87%"])
        XCTAssertEqual(resumed.conversationID, first.conversationID)
        XCTAssertNotEqual(resumed.tailID, first.tailID)
        let timeline = try await store.fetchCoordinatorTimeline(id: group)
        XCTAssertEqual(timeline.conversations.count, 3)
        XCTAssertEqual(timeline.messagesByConversation[first.conversationID]?.count, 4)
        XCTAssertEqual(timeline.messagesByConversation[second.conversationID]?.count, 2)
        XCTAssertEqual(timeline.messagesByConversation[third.conversationID]?.count, 2)
        let active = await settings.currentActiveConversationID()
        XCTAssertEqual(active, direct.id)
        let stale = await CoordinatorDispatch.withTarget(
            text: "Repeat", in: group, task: first, to: scout, roster: roster,
            settings: settings, store: store, isCurrent: { true }
        ) { _ in
            XCTFail("Stale tail accepted")
            return true
        }
        XCTAssertFalse(stale)
    }

    func testRecreatingAnIdenticalRoleOnAReplacementServerCannotInheritOldHistory() async throws {
        let original = try await configured()
        let scout = try XCTUnwrap(original.eligible.first { $0.ref == office })
        let task = try await simulate("Check disk", reply: "87%", to: scout, roster: original)
        let rows = try await store.fetchCoordinatorConversations(id: group)
        let directCheck = try XCTUnwrap(CoordinatorDispatch.directCheck(
            for: XCTUnwrap(rows.first), to: scout.snapshot, settings: settings, store: store
        ))
        // Opening the same child as a direct chat still works when routing
        // is off. A later change of endpoint withdraws both permissions.
        await settings.setCoordinatorEnabled(false)
        let direct = try await SharedInboxRouting.resolveOrMint(
            overrideConversationID: task.conversationID, settings: settings, store: store, awaitAccess: {}
        )
        XCTAssertEqual(direct.conversationID, task.conversationID)
        let validBefore = await directCheck()
        XCTAssertTrue(validBefore)
        await settings.setCoordinatorEnabled(true)
        await settings.setRemoteAgentURL(URL(string: "https://other.example.test")!, for: office)
        await settings.setCoordinatorProfile(scout.profile, for: office)
        let roster = await settings.coordinatorRoster()
        XCTAssertNil(roster.issue)
        let replacement = try XCTUnwrap(roster.eligible.first { $0.ref == office })
        let accepted = await CoordinatorDispatch.withTarget(
            text: "And yesterday?", in: group, task: task, to: replacement, roster: roster,
            settings: settings, store: store, isCurrent: { true }
        ) { _ in
            XCTFail("A replacement received an old conversation")
            return true
        }
        XCTAssertFalse(accepted)
        let validAfter = await directCheck()
        XCTAssertFalse(validAfter)
        do {
            _ = try await SharedInboxRouting.resolveOrMint(
                overrideConversationID: task.conversationID, settings: settings, store: store, awaitAccess: {}
            )
            XCTFail("Opening the task directly must enforce its original destination.")
        } catch AppError.remoteAgentNotConfigured {}
        let remaining = try await store.fetchCoordinatorConversations(id: group)
        XCTAssertEqual(remaining.map(\.id), [task.conversationID])
    }

    func testDuplicatePreparationAndChangedReviewLeaveNoEmptyTask() async throws {
        let roster = try await configured()
        let scout = try XCTUnwrap(roster.eligible.first { $0.ref == office })
        let text = "Check disk"
        let accepted = await CoordinatorDispatch.withTarget(
            text: text, in: group, task: nil, to: scout, roster: roster,
            settings: settings, store: store, isCurrent: { true }
        ) { review in
            let duplicate = await CoordinatorDispatch.withTarget(
                text: text, in: group, task: nil, to: scout, roster: roster,
                settings: settings, store: store, isCurrent: { true }
            ) { _ in
                XCTFail("Two owners accepted one review")
                return true
            }
            XCTAssertFalse(duplicate)
            let edited = await review.canAppend("Different task", in: review.conversationID, to: scout.snapshot)
            XCTAssertFalse(edited)
            await settings.setCoordinatorAutomatic(true)
            return await review.canAppend(text, in: review.conversationID, to: scout.snapshot)
        }
        XCTAssertFalse(accepted)
        let rows = try await store.fetchCoordinatorConversations(id: group)
        XCTAssertTrue(rows.isEmpty)
    }

    func testCancellingBeforeTheRetainedSendTaskWritesReleasesTheEmptyMint() async throws {
        let roster = try await configured()
        let scout = try XCTUnwrap(roster.eligible.first { $0.ref == office })
        let text = "Check disk"
        let operation = Task { @MainActor [self] in
            await CoordinatorDispatch.withTarget(
                text: text, in: group, task: nil, to: scout, roster: roster,
                settings: settings, store: store, isCurrent: { true }
            ) { review in
                withUnsafeCurrentTask { $0?.cancel() }
                // This simulates the view model's independent send task.
                // Its owner may be gone even though this task is running.
                return await Task { @MainActor in
                    XCTAssertFalse(Task.isCancelled)
                    return await review.canAppend(text, in: review.conversationID, to: scout.snapshot)
                }.value
            }
        }
        let accepted = await operation.value
        XCTAssertFalse(accepted)
        let rows = try await store.fetchCoordinatorConversations(id: group)
        XCTAssertTrue(rows.isEmpty)
    }

    func testNavigationAfterAcceptanceDoesNotWithdrawSendButConfigurationChangeDoes() async throws {
        let roster = try await configured()
        let scout = try XCTUnwrap(roster.eligible.first { $0.ref == office })
        let text = "Check disk"
        let owner = DraftOwner()
        let session = fixture()
        defer {
            session.invalidateAndCancel()
            MockURLProtocol.requestHandler = nil
        }
        MockURLProtocol.requestHandler = { _ in
            XCTFail("The review expired before the POST.")
            throw URLError(.badURL)
        }
        let accepted = await CoordinatorDispatch.withTarget(
            text: text, in: group, task: nil, to: scout, roster: roster,
            settings: settings, store: store, isCurrent: { owner.current }
        ) { review in
            guard await review.canAppend(text, in: review.conversationID, to: scout.snapshot),
                  let user = try? await store.appendMessage(
                    role: "user", text: text, conversationID: review.conversationID, sourceDevice: "iphone",
                    status: "sending", coordinatorGuard: review.appendGuard
                  ) else { return false }
            owner.current = false
            let live = await review.canDispatch(afterAppending: user.id)
            XCTAssertTrue(live)
            let client = RemoteAgentClient { [settings, home] _ in
                await settings.setCoordinatorProfile(CoordinatorProfile(), for: home)
                return true
            }
            do {
                _ = try await client.send(
                    backend: scout.snapshot.backend, ref: scout.ref, url: scout.snapshot.url,
                    token: "", authScheme: .none, newUserText: text, fileServerReady: false,
                    validateReviewedDestination: { await review.canDispatch(afterAppending: user.id) },
                    transport: .unevaluated(session: session)
                )
                return false
            } catch is CancellationError {
                return true
            } catch {
                XCTFail("A withdrawn review must end as a cancellation.")
                return false
            }
        }
        XCTAssertTrue(accepted)
    }

    func testSwitchingTopicsRetainsTheDraftAndItsExactReplyTarget() async throws {
        let roster = try await configured()
        let office = try XCTUnwrap(roster.eligible.first)
        let answer = try await simulate("Check the backup", reply: "Complete", to: office, roster: roster)
        let nav = CoordinatorNavigation(settings: settings, store: store)
        await nav.refresh()
        nav.open(group)
        let topic = try XCTUnwrap(nav.chat)
        await topic.reload()
        let row = try XCTUnwrap(topic.rows.last)
        topic.reply(to: row)
        topic.draft = "Check that one again"
        nav.newChat()
        let other = try XCTUnwrap(nav.chat)
        other.draft = "An unrelated note"
        nav.leave()
        XCTAssertTrue(nav.unfinishedTopics.contains(other.id))
        nav.open(group)
        let restored = try XCTUnwrap(nav.chat)
        XCTAssertEqual(restored.draft, "Check that one again")
        XCTAssertEqual(restored.replyingTo?.ref, answer)
        XCTAssertTrue(restored.lockedForSend)
        await restored.reload()
        XCTAssertFalse(restored.lockedForSend)
        nav.open(other.id)
        XCTAssertEqual(nav.chat?.draft, "An unrelated note")
        XCTAssertNil(nav.chat?.replyingTo)
    }

    func testFailedFollowUpCannotFallThroughToAutomaticRouting() async throws {
        let roster = try await configured()
        let office = try XCTUnwrap(roster.eligible.first)
        let answer = try await simulate("Inspect backup", reply: "All good", to: office, roster: roster)
        _ = try await store.appendMessage(role: "user", text: "Which date?", conversationID: answer.conversationID,
                                          sourceDevice: "phone", status: "failed")
        let nav = CoordinatorNavigation(settings: settings, store: store)
        await nav.refresh()
        nav.open(group)
        let topic = try XCTUnwrap(nav.chat)
        await topic.reload()
        let reply = try XCTUnwrap(topic.rows.first { $0.id == answer.tailID })
        topic.reply(to: reply)
        topic.draft = "Same one"
        XCTAssertTrue(topic.lockedForSend)
        await topic.submit(resolver: .init())
        XCTAssertNil(topic.review)
        XCTAssertTrue(topic.replyUnavailable)
        topic.unpin()
        XCTAssertFalse(topic.lockedForSend)
        XCTAssertEqual(topic.draft, "Same one")
        let context = try await CoordinatorTasks.context(in: group, store: store)
        XCTAssertTrue(context.hasUnresolvedTasks)
        XCTAssertTrue(context.tasks.isEmpty)
    }
}
