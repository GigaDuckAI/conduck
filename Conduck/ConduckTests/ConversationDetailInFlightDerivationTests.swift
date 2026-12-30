// SPDX-License-Identifier: Apache-2.0

// Conduck
// ConversationDetailInFlightDerivationTests.swift
//
// The thread's in-flight state is DERIVED from `InFlightTurnRegistry`, not
// stored on the view model. That is what makes the wait indicator and Stop
// survive `ContentView.syncDetailVM()` discarding the VM on a navigation pop and
// minting a fresh one on the way back — the old behaviour was a new VM starting
// at `inFlightStartedAt == nil`, so a thread with a live request rendered no
// spinner and a composer that offered Send.
//
// The properties pinned here:
//   • a VM that dispatched NOTHING still shows the wait when this device holds a
//     claim for its conversation (the navigate-away-and-back case);
//   • Stop is offered ONLY for a claim registered as cancellable — a Mac cannot
//     cancel an iPhone-owned turn, and the macOS share drainer / CarPlay
//     uploader hold no cancel handle at all;
//   • the identity a Stop carries survives the round trip through
//     `cancelApplies`, so a cancel aimed at a registry-owned turn is not
//     silently dropped;
//   • overlapping claims: ending the OLDER one leaves the thread waiting;
//   • the macOS pre-dispatch window (claimed, nothing dispatched) still shows no
//     wait and no Stop — the regression `ConversationDetailViewModelWaitIndicatorTests`
//     guards, restated against the derived properties;
//   • a claim on another conversation, and an aged-out claim, are both invisible
//     here.
//
// These do NOT exercise the send path: `sendUserTurn` reaches
// `ConversationStore.shared` directly, so the registry is driven manually — the
// same seam production's `beginInFlight`/`endInFlight` use.

import XCTest
@testable import Conduck

@MainActor
final class ConversationDetailInFlightDerivationTests: XCTestCase {

    private var registry: InFlightTurnRegistry { InFlightTurnRegistry.shared }

    override func setUp() async throws {
        try await super.setUp()
        InFlightTurnRegistry._resetForTesting()
    }

    override func tearDown() async throws {
        InFlightTurnRegistry._resetForTesting()
        try await super.tearDown()
    }

    private func makeViewModel(_ id: UUID = UUID()) -> ConversationDetailViewModel {
        ConversationDetailViewModel(conversationID: id)
    }

    // MARK: - Navigate away and back

    /// THE fix. This VM dispatched nothing and owns no `Task`; the turn belongs
    /// to the instance the navigation stack threw away.
    func testAFreshViewModelInheritsALiveTurnFromTheRegistry() {
        let id = UUID()
        let started = Date()
        registry.noteBegan(id, lane: .viewModel, isCancellable: true, at: started)

        let vm = makeViewModel(id)
        XCTAssertNil(vm.inFlightStartedAt, "This instance dispatched nothing of its own.")
        XCTAssertEqual(vm.liveTurnStartedAt, started,
                       "The elapsed clock must count from when the TURN started, not from this VM's birth.")
        XCTAssertTrue(vm.showsGatewayWaitIndicator,
                      "Navigating away and back must not lose the spinner while the request is still running.")
        XCTAssertTrue(vm.canStopLiveTurn,
                      "A viewModel-lane claim is cancellable, so the composer keeps offering Stop.")
    }

    /// The claim ending is the ONLY bookkeeping — nothing has to reach back into
    /// a VM that may no longer exist.
    func testReleasingTheClaimClearsTheDerivedState() {
        let id = UUID()
        let token = registry.noteBegan(id, lane: .viewModel, isCancellable: true)
        let vm = makeViewModel(id)
        XCTAssertTrue(vm.showsGatewayWaitIndicator)

        registry.noteEnded(token)
        XCTAssertNil(vm.liveTurnStartedAt)
        XCTAssertFalse(vm.showsGatewayWaitIndicator)
        XCTAssertFalse(vm.canStopLiveTurn)
    }

    /// A claim on a neighbouring thread is not this thread's business.
    func testAClaimOnAnotherConversationIsInvisible() {
        registry.noteBegan(UUID(), lane: .viewModel, isCancellable: true)
        let vm = makeViewModel()
        XCTAssertNil(vm.liveTurnStartedAt)
        XCTAssertFalse(vm.showsGatewayWaitIndicator)
        XCTAssertFalse(vm.canStopLiveTurn)
    }

    /// A VM deallocated mid-flight cannot detach its own claim, so a leaked claim
    /// ages out rather than pinning a spinner forever.
    func testAnExpiredClaimNoLongerDrivesTheThread() {
        let id = UUID()
        registry.noteBegan(
            id,
            lane: .viewModel,
            isCancellable: true,
            at: Date().addingTimeInterval(-InFlightTurnRegistry.claimTTL - 60)
        )
        let vm = makeViewModel(id)
        XCTAssertNil(vm.liveTurnStartedAt)
        XCTAssertFalse(vm.showsGatewayWaitIndicator)
        XCTAssertFalse(vm.canStopLiveTurn)
    }

    // MARK: - Overlapping claims

    /// Two turns can overlap in one conversation (a Watch relay racing an in-app
    /// send). Ending the older must leave the thread waiting on the survivor — a
    /// conversation-keyed registry would strand a live request with no spinner.
    func testEndingTheOlderOfTwoClaimsLeavesTheThreadWaiting() {
        let id = UUID()
        let started = Date()
        let older = registry.noteBegan(id, lane: .viewModel, isCancellable: true, at: started)
        registry.noteBegan(id, lane: .backgroundConverse, isCancellable: true,
                           at: started.addingTimeInterval(20))
        let vm = makeViewModel(id)
        XCTAssertEqual(vm.liveTurnStartedAt, started,
                       "The clock reports the OLDEST live turn — the one the user has been waiting on.")

        registry.noteEnded(older)
        XCTAssertTrue(vm.showsGatewayWaitIndicator)
        XCTAssertEqual(vm.liveTurnStartedAt, started.addingTimeInterval(20))
    }

    // MARK: - Stop is offered only for a handle this device can use

    /// The macOS share drainer registers `isCancellable: false`: the turn is
    /// visible to this process but there is nothing to cancel it with.
    func testANonCancellableClaimShowsTheWaitButOffersNoStop() {
        let id = UUID()
        registry.noteBegan(id, lane: .shareDrain, isCancellable: false)
        let vm = makeViewModel(id)
        XCTAssertTrue(vm.showsGatewayWaitIndicator,
                      "The user must still see that the gateway is working.")
        XCTAssertFalse(vm.canStopLiveTurn,
                       "A Stop here would call a cancel with no handle behind it and do nothing.")
    }

    /// A CarPlay upload is not cancellable through `BackgroundRemoteAgent.cancel`
    /// either — and a cancellable sibling claim on the SAME conversation is what
    /// legitimately re-lights Stop.
    func testACancellableSiblingClaimRestoresStop() {
        let id = UUID()
        registry.noteBegan(id, lane: .carPlay, isCancellable: false)
        let vm = makeViewModel(id)
        XCTAssertFalse(vm.canStopLiveTurn)

        registry.noteBegan(id, lane: .backgroundConverse, isCancellable: true)
        XCTAssertTrue(vm.canStopLiveTurn,
                      "Some live claim on this conversation now carries a usable handle.")
    }

    /// This VM's own dispatch is always stoppable — it holds the `Task` (macOS)
    /// or the background session's conversation handle (iOS).
    func testThisInstancesOwnTurnIsAlwaysStoppable() {
        let vm = makeViewModel()
        vm.inFlightStartedAt = Date()
        XCTAssertTrue(vm.canStopLiveTurn)
        XCTAssertTrue(vm.showsGatewayWaitIndicator)
    }

    /// The stored stamp wins over the registry so the elapsed clock and the turn
    /// token agree with the turn this instance actually dispatched.
    func testThisInstancesOwnStampTakesPrecedence() {
        let id = UUID()
        let ownStamp = Date(timeIntervalSince1970: 2_000)
        registry.noteBegan(id, lane: .backgroundConverse, isCancellable: true)
        let vm = makeViewModel(id)
        vm.inFlightStartedAt = ownStamp
        XCTAssertEqual(vm.liveTurnStartedAt, ownStamp)
        XCTAssertEqual(vm.inFlightTurnToken, ownStamp)
    }

    // MARK: - The Stop a registry-owned turn renders must survive its own trip

    /// `cancelInFlight(expecting:)` drops a token that no longer names the live
    /// turn. A Stop rendered for a registry-owned turn carries that turn's stamp,
    /// so the comparison has to be against the DERIVED stamp — comparing to the
    /// (nil) stored one would drop every such cancel silently.
    func testAStopRenderedForARegistryOwnedTurnStillApplies() {
        let id = UUID()
        registry.noteBegan(id, lane: .backgroundConverse, isCancellable: true)
        let vm = makeViewModel(id)

        let rendered = vm.inFlightTurnToken   // what the composer captured
        XCTAssertNotNil(rendered)
        XCTAssertTrue(
            ConversationDetailViewModel.cancelApplies(expecting: rendered, current: vm.liveTurnStartedAt),
            "A Stop aimed at the turn on screen must reach it, whoever dispatched it."
        )
    }

    /// The bystander guard still holds across the derived stamp: once the turn
    /// the Stop was rendered for has resolved, the click stops nothing.
    func testAStopIsStillDroppedOnceItsTurnResolved() {
        let id = UUID()
        let token = registry.noteBegan(id, lane: .backgroundConverse, isCancellable: true)
        let vm = makeViewModel(id)
        let rendered = vm.inFlightTurnToken

        registry.noteEnded(token)
        XCTAssertFalse(
            ConversationDetailViewModel.cancelApplies(expecting: rendered, current: vm.liveTurnStartedAt),
            "Nothing is running; a late Stop must not be applied to whatever starts next."
        )
    }

    // MARK: - The pre-dispatch window is unchanged

    /// macOS claims `isAwaitingReply` synchronously, several awaits before the
    /// turn is dispatched. Nothing the user reads as "the agent is working" may
    /// be true there, and a Stop there would have no task behind it.
    func testTheClaimAloneStillShowsNoWaitAndNoStop() {
        let vm = makeViewModel()
        vm.isAwaitingReply = true
        XCTAssertFalse(vm.showsGatewayWaitIndicator,
                       "The registry is only claimed at dispatch, so the pre-dispatch window stays silent.")
        XCTAssertFalse(vm.canStopLiveTurn,
                       "The composer must render a disabled Send here, not a Stop that lies.")
    }

    // MARK: - Phone preparation and upload

    #if os(iOS)
    func testStopFromReopenedThreadDuringFileProbeCannotDispatchOrStopSibling() async throws {
        let id = UUID()
        let now = Date()
        let turn = ConverseTurnHandle(userMessageID: UUID(), startedAt: now)
        let sibling = ConverseTurnHandle(userMessageID: UUID(), startedAt: now.addingTimeInterval(1))
        registry.noteBegan(id, lane: .viewModel, isCancellable: true, turn: turn, at: now)
        registry.noteBegan(id, lane: .viewModel, isCancellable: true, turn: sibling, at: sibling.startedAt)
        let reopened = makeViewModel(id)
        let token = try XCTUnwrap(reopened.inFlightTurnToken)
        XCTAssertTrue(reopened.canStopLiveTurn)
        do {
            _ = try await turn.probe {
                await reopened.cancelInFlight(expecting: token)
                // Simulate a probe that returned successfully despite Stop.
                return true
            }
            XCTFail("The stopped probe must not allow request assembly to continue.")
        } catch is CancellationError {}
        XCTAssertFalse(turn.handOff(photoBodyBytes: 1200))
        XCTAssertNil(turn.progress)
        XCTAssertTrue(sibling.handOff(photoBodyBytes: 1200))
    }

    func testStopBetweenProbeAndDispatchDoesNotPoisonRetryOfSameMessage() {
        let id = UUID()
        let now = Date()
        let message = UUID()
        let turn = ConverseTurnHandle(userMessageID: message, startedAt: now)
        let token = registry.noteBegan(id, lane: .viewModel, isCancellable: true, turn: turn, at: now)
        let reopened = makeViewModel(id)
        reopened.cancelInFlight(expecting: now)
        XCTAssertFalse(turn.handOff(photoBodyBytes: nil))
        registry.noteEnded(token)

        let retry = ConverseTurnHandle(userMessageID: message, startedAt: now.addingTimeInterval(1))
        registry.noteBegan(id, lane: .viewModel, isCancellable: true, turn: retry, at: retry.startedAt)
        reopened.cancelInFlight(expecting: now) // stale tap
        XCTAssertTrue(retry.handOff(photoBodyBytes: nil))
        XCTAssertNil(reopened.photoUploadProgress, "A text request has no photo progress.")
        XCTAssertTrue(retry.requestStop(), "After handoff, Stop must reach the transport.")
    }

    func testPhotoProgressFollowsExactTurnThroughReopenAndHandoff() {
        let id = UUID()
        let now = Date()
        let turn = ConverseTurnHandle(userMessageID: UUID(), startedAt: now)
        let token = registry.noteBegan(id, lane: .viewModel, isCancellable: true, turn: turn, at: now)
        XCTAssertTrue(turn.handOff(photoBodyBytes: 1200, at: now))
        let reopened = makeViewModel(id)
        XCTAssertEqual(
            reopened.photoUploadProgress,
            PhotoUploadProgress(sent: 0, expected: 1200, lastProgressAt: now)
        )
        let advanced = now.addingTimeInterval(2)
        turn.noteUpload(sent: 300, at: advanced)
        turn.noteUpload(sent: 200, at: now.addingTimeInterval(5))
        turn.noteUpload(sent: 300, at: now.addingTimeInterval(6))
        // A separate background send on the same thread already finished uploading.
        registry.noteDispatched(id, at: now.addingTimeInterval(7))
        XCTAssertNil(reopened.liveTurnDispatchedAt)
        XCTAssertEqual(
            reopened.photoUploadProgress,
            PhotoUploadProgress(sent: 300, expected: 1200, lastProgressAt: advanced)
        )
        let finished = now.addingTimeInterval(10)
        registry.noteDispatched(id, turn: turn, at: finished)
        turn.noteUpload(sent: 900, at: finished) // callback queued before completion
        XCTAssertEqual(reopened.liveTurnDispatchedAt, finished)
        XCTAssertNil(reopened.photoUploadProgress)
        registry.noteEnded(token)
        XCTAssertNil(registry.activeTurn(id))
    }

    func testPhotoProgressThrottlesBurstsButKeepsReportingSlowMovement() {
        var reporter = BackgroundRemoteAgent.PhotoUploadReporter(expected: 1_000_000)
        let now = Date()
        XCTAssertTrue(reporter.shouldPublish(sent: 1, at: now))
        XCTAssertFalse(reporter.shouldPublish(sent: 2, at: now.addingTimeInterval(0.01)))
        XCTAssertTrue(reporter.shouldPublish(sent: 3, at: now.addingTimeInterval(1)))
        XCTAssertFalse(reporter.shouldPublish(sent: 3, at: now.addingTimeInterval(12)))
        XCTAssertTrue(reporter.shouldPublish(sent: 4, at: now.addingTimeInterval(13)))
        XCTAssertFalse(reporter.shouldPublish(sent: 1_000_000, at: now.addingTimeInterval(14)))
    }

    func testBurstEndingJustBeforeAStallPublishesItsLatestPercentage() {
        var reporter = BackgroundRemoteAgent.PhotoUploadReporter(expected: 100_000)
        let now = Date()
        XCTAssertTrue(reporter.shouldPublish(sent: 1_000, at: now))
        XCTAssertTrue(reporter.shouldPublish(sent: 90_000, at: now.addingTimeInterval(0.1)))
        XCTAssertFalse(reporter.shouldPublish(sent: 90_001, at: now.addingTimeInterval(0.11)))
    }

    func testOnlyMainWindowRetryExposesItsReplyAsAReviewOpportunity() async throws {
        let store = ConversationStore(inMemory: true)
        for popover in [true, false] {
            let conversation = try await store.createConversation(backend: "openclaw")
            let message = try await store.appendMessage(
                role: "user", text: "caption", conversationID: conversation.id,
                sourceDevice: "mac", status: "failed"
            )
            let sender = makeViewModel(conversation.id)
            let claimed = await sender.claimRetry(
                message, omittingPhotos: false, fromPopover: popover, store: store
            )
            XCTAssertTrue(claimed)
            let turn = try XCTUnwrap(sender.liveTurn)
            XCTAssertEqual(sender.foregroundReplyID, popover ? nil : turn.replyMessageID)
            let reopened = makeViewModel(conversation.id)
            XCTAssertEqual(reopened.liveTurn, turn)
            XCTAssertNil(reopened.foregroundReplyID)
        }
    }

    func testBusyThreadCannotEnablePhotoOmissionThroughAStaleRetry() async throws {
        let store = ConversationStore(inMemory: true)
        let conversation = try await store.createConversation(backend: "openclaw")
        let message = try await store.appendMessage(
            role: "user", text: "caption", conversationID: conversation.id,
            sourceDevice: "phone", status: "failed"
        )
        let vm = makeViewModel(conversation.id)
        vm.isAwaitingReply = true
        let busyClaim = await vm.claimRetry(message, omittingPhotos: true, store: store)
        XCTAssertFalse(busyClaim)
        vm.isAwaitingReply = false

        let token = registry.noteBegan(conversation.id, lane: .backgroundConverse, isCancellable: true)
        let reopenedClaim = await vm.claimRetry(message, omittingPhotos: true, store: store)
        XCTAssertFalse(reopenedClaim)
        let unchanged = try await store.fetchConversation(id: conversation.id)
        XCTAssertEqual(unchanged?.hideEarlierPhotos, false)
        registry.noteEnded(token)

        let claimed = await vm.claimRetry(message, omittingPhotos: true, store: store)
        XCTAssertTrue(claimed)
        let updated = try await store.fetchConversation(id: conversation.id)
        XCTAssertEqual(updated?.hideEarlierPhotos, true)
        XCTAssertFalse(vm.canRetryNow)
    }

    func testPhotoOmissionRollsBackOnFailedSaveAndLostRetryClaim() async throws {
        let store = ConversationStore(inMemory: true)
        let conversation = try await store.createConversation(backend: "openclaw")
        let message = try await store.appendMessage(
            role: "user", text: "caption", conversationID: conversation.id,
            sourceDevice: "phone", status: "failed"
        )
        await store._failNextRetrySaveForTesting()
        let failed = await store.beginRetry(messageID: message.id, omittingPhotosIn: conversation.id)
        XCTAssertFalse(failed)
        let ordinaryRetry = await store.beginRetry(messageID: message.id)
        XCTAssertTrue(ordinaryRetry)
        let staleRetry = await store.beginRetry(messageID: message.id, omittingPhotosIn: conversation.id)
        XCTAssertFalse(staleRetry)
        let unchanged = try await store.fetchConversation(id: conversation.id)
        XCTAssertEqual(unchanged?.hideEarlierPhotos, false)
    }
    #endif
}
