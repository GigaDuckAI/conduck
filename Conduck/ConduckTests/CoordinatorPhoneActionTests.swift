// SPDX-License-Identifier: Apache-2.0

// Use the Shortcut's actual explicit mint and revalidation with isolated
// stores. Prompt tests drive a SpeakEngine and an audio-session double.
// No Siri invocation, microphone, gateway or real speech synthesis is needed.

#if os(iOS)
import XCTest
@testable import Conduck

@MainActor
final class CoordinatorPhoneActionTests: XCTestCase {
    private let office = RemoteAgentRef.builtin(.openclaw)
    private let home = RemoteAgentRef.builtin(.hermes)
    private let store = ConversationStore(inMemory: true)
    private let settings = SettingsManager(
        dependencies: .inMemory(), proAccess: { ProAccessSnapshot(hasProAccess: true) }
    )
    private let request = "Check the office server."

    private func configuredRecipient() async throws -> CoordinatorVoiceOption {
        await settings.setCoordinatorEnabled(true)
        try await settings.setRemoteAgentToken("example-decision", for: RemoteAgentRef.builtin(.openrouter))
        for ref in [office, home] {
            await settings.setRemoteAgentURL(URL(string: "https://gateway.example.test")!, for: ref)
            await settings.setRemoteAgentAuthScheme(.none, for: ref)
            await settings.setCoordinatorProfile(CoordinatorProfile(
                included: true, capabilities: [ref == office ? .code : .household],
                voiceAlias: ref == office ? "Office" : "Home"
            ), for: ref)
        }
        let roster = await settings.coordinatorRoster()
        XCTAssertNil(roster.issue)
        let candidate = try XCTUnwrap(roster.eligible.first { $0.ref == office })
        return try XCTUnwrap(CoordinatorVoiceOption(candidate: candidate))
    }

    func testNamedApprovalMintsOnlyTheChosenGatewayAndLeavesQuickCaptureAlone() async throws {
        let option = try await configuredRecipient()
        let existing = try await store.createConversation(backend: home.rawString)
        await settings.recordActiveConversation(existing.id)
        let review = try await CoordinatorPhoneAction.prepare(request, to: option, settings: settings, store: store)
        let fresh = try await store.fetchConversation(id: review.route.conversationID)
        XCTAssertEqual(fresh?.backend, office.rawString)
        XCTAssertEqual(fresh?.coordinatorID, ConversationRecord.coordinatorHomeID)
        XCTAssertNotEqual(fresh?.id, existing.id)
        XCTAssertEqual(review.route.ref, office)
        let pointer = await settings.currentActiveConversationID()
        XCTAssertEqual(pointer, existing.id)
        let current = await review.isCurrent(settings: settings)
        XCTAssertTrue(current)

        // Even an edit to another included role invalidates this decision.
        await settings.setCoordinatorProfile(CoordinatorProfile(
            included: true, capabilities: [.smartHome], voiceAlias: "Home"
        ), for: home)
        let changed = await review.isCurrent(settings: settings)
        XCTAssertFalse(changed)
    }

    private func answeredTask(
        _ recipient: CoordinatorVoiceOption, group: UUID? = ConversationRecord.coordinatorHomeID, backend: String = "openclaw"
    ) async throws -> CoordinatorTaskRef {
        let id = UUID()
        let seal = CoordinatorTasks.seal(id: id, destination: recipient.destination)
        let row = try await store.createConversation(id: id, backend: backend,
                                                     coordinatorID: group, coordinatorSeal: group == nil ? nil : seal)
        _ = try await store.appendMessage(role: "user", text: request, conversationID: row.id,
                                          sourceDevice: "iphone", status: "sent")
        let answer = try await store.appendMessage(role: "agent", text: "Disk usage is 87%.",
                                                   conversationID: row.id, sourceDevice: "iphone")
        return CoordinatorTaskRef(conversationID: row.id, tailID: answer.id, seal: seal)
    }

    func testResumingBindsToTheReviewedAnswerEvenWhenAnotherTaskUsedTheSameGateway() async throws {
        let option = try await configuredRecipient()
        let selected = try await answeredTask(option)
        let another = try await answeredTask(option)
        let direct = try await store.createConversation(backend: office.rawString)
        await settings.recordActiveConversation(direct.id)
        let review = try await CoordinatorPhoneAction.prepare(
            "And yesterday?", to: option, resuming: selected, settings: settings, store: store
        )
        XCTAssertEqual(review.route.conversationID, selected.conversationID)
        let current = await review.isCurrent(settings: settings)
        XCTAssertTrue(current)
        let next = try await store.appendMessage(role: "user", text: review.text, conversationID: selected.conversationID,
                                                 sourceDevice: "iphone", status: "sending")
        let accepted = await review.isCurrent(afterAppending: next.id, settings: settings)
        XCTAssertTrue(accepted)
        let stale = await review.isCurrent(settings: settings)
        XCTAssertFalse(stale, "The same reviewed answer cannot authorize a second send.")
        let pointer = await settings.currentActiveConversationID()
        XCTAssertEqual(pointer, direct.id)
        let untouched = try await store.fetchMessages(for: another.conversationID)
        XCTAssertEqual(untouched.map(\.role), ["user", "agent"])

        _ = try await store.appendMessage(role: "user", text: "A concurrent turn", conversationID: selected.conversationID,
                                          sourceDevice: "watch-voice", status: "sending")
        let superseded = await review.isCurrent(afterAppending: next.id, settings: settings)
        XCTAssertFalse(superseded, "A concurrent append must close the original dispatch gate.")
    }

    func testDirectOtherGroupWrongRecipientStaleAndDeletedTargetsNeverMintAFallback() async throws {
        let option = try await configuredRecipient()
        let direct = try await answeredTask(option, group: nil)
        let otherGroup = try await answeredTask(option, group: UUID())
        let otherGateway = try await answeredTask(option, backend: home.rawString)
        let stale = try await answeredTask(option)
        _ = try await store.appendMessage(role: "user", text: "Newer", conversationID: stale.conversationID,
                                          sourceDevice: "watch-voice", status: "sending")
        let deleted = try await answeredTask(option)
        try await store.deleteConversation(id: deleted.conversationID)
        let before = try await store.fetchConversations()
        for target in [direct, otherGroup, otherGateway, stale, deleted] {
            do {
                _ = try await CoordinatorPhoneAction.prepare(
                    "And yesterday?", to: option, resuming: target, settings: settings, store: store
                )
                XCTFail("An unavailable task must never give rise to a new one.")
            } catch CoordinatorVoiceProblem.changed {}
        }
        let after = try await store.fetchConversations()
        XCTAssertEqual(Set(after.map(\.id)), Set(before.map(\.id)))
    }

    func testAutomaticRequiresTheLiveModeAndExactFreshRosterBeforeMintAndAfterApproval() async throws {
        let option = try await configuredRecipient()
        await settings.setCoordinatorAutomatic(true)
        let roster = await settings.coordinatorRoster()
        let stamp = try CoordinatorConsultation.stamp(
            roster.eligible.compactMap(CoordinatorVoiceOption.init(candidate:)),
            roster: roster, token: XCTUnwrap(roster.token)
        )
        let review = try await CoordinatorPhoneAction.prepare(
            request, to: option, automatic: true, expectedStamp: stamp, settings: settings, store: store
        )
        await settings.setCoordinatorAutomatic(false)
        let stillOpen = await review.isCurrent(settings: settings)
        XCTAssertFalse(stillOpen)
        do {
            _ = try await CoordinatorPhoneAction.prepare(
                request, to: option, automatic: true, expectedStamp: stamp, settings: settings, store: store
            )
            XCTFail("Review-first cannot accept an automatic release.")
        } catch CoordinatorVoiceProblem.changed {}
        await settings.setCoordinatorAutomatic(true)
        await settings.setCoordinatorProfile(CoordinatorProfile(
            included: true, capabilities: [.smartHome], voiceAlias: "Home"
        ), for: home)
        do {
            _ = try await CoordinatorPhoneAction.prepare(
                request, to: option, automatic: true, expectedStamp: stamp, settings: settings, store: store
            )
            XCTFail("An edit to another included role invalidates the settings used for the decision.")
        } catch CoordinatorVoiceProblem.changed {}
        let rows = try await store.fetchCoordinatorConversations()
        XCTAssertEqual(rows.map(\.id), [review.route.conversationID])
    }

    func testReplacedDestinationCannotInheritApprovalEvenUnderTheSameAlias() async throws {
        let option = try await configuredRecipient()
        await settings.setRemoteAgentCertFingerprint(String(repeating: "b", count: 64), for: office)
        await settings.setCoordinatorProfile(CoordinatorProfile(
            included: true, capabilities: [.code], voiceAlias: "Office"
        ), for: office)
        let roster = await settings.coordinatorRoster()
        XCTAssertNil(roster.issue)
        do {
            _ = try await CoordinatorPhoneAction.prepare(request, to: option, settings: settings, store: store)
            XCTFail("An old review must not authorize the replacement connection.")
        } catch AppError.remoteAgentNotConfigured {}
        let chats = try await store.fetchConversations()
        XCTAssertTrue(chats.isEmpty)
    }

    func testReprofiledGatewayCannotReceiveThePreviousServersHistory() async throws {
        let option = try await configuredRecipient()
        let target = try await answeredTask(option)
        await settings.setRemoteAgentURL(URL(string: "https://replacement.example.test")!, for: office)
        await settings.setCoordinatorProfile(CoordinatorProfile(
            included: true, capabilities: [.code], voiceAlias: "Office"
        ), for: office)
        let roster = await settings.coordinatorRoster()
        let replacement = try XCTUnwrap(
            roster.eligible.first { $0.ref == office }.flatMap(CoordinatorVoiceOption.init(candidate:))
        )
        XCTAssertEqual(replacement.ref, option.ref)
        XCTAssertNotEqual(replacement.destination, option.destination)
        do {
            _ = try await CoordinatorPhoneAction.prepare(
                "And yesterday?", to: replacement, resuming: target, settings: settings, store: store
            )
            XCTFail("The new server owns the slot but did not earn access to an earlier task.")
        } catch CoordinatorVoiceProblem.changed {}
        let untouched = try await store.fetchMessages(for: target.conversationID)
        XCTAssertEqual(untouched.map(\.role), ["user", "agent"])
    }

    func testSharedHopRejectsChangedWordsOrAnUnreviewedAttachment() async throws {
        let option = try await configuredRecipient()
        let review = try await CoordinatorPhoneAction.prepare(request, to: option, settings: settings, store: store)
        for (text, images) in [("A different request", [String]()), (request, ["an attachment"])] {
            do {
                try await ConverseIntent.runConverseHop(
                    userText: text, imageDataURIs: images, capture: .coordinator(review)
                )
                XCTFail("The confirmed request did not cover this payload.")
            } catch CoordinatorClientError.invalidInput {}
        }
    }

    func testDisablingCoordinatorClosesBothMintAndDispatch() async throws {
        let option = try await configuredRecipient()
        let review = try await CoordinatorPhoneAction.prepare(request, to: option, settings: settings, store: store)
        await settings.setCoordinatorEnabled(false)
        let current = await review.isCurrent(settings: settings)
        XCTAssertFalse(current)
        do {
            _ = try await CoordinatorPhoneAction.prepare(request, to: option, settings: settings, store: store)
            XCTFail("A disabled Coordinator must not mint another chat.")
        } catch AppError.remoteAgentNotConfigured {}
        let chats = try await store.fetchConversations()
        XCTAssertEqual(chats.map(\.id), [review.route.conversationID])
    }

    func testReviewWithdrawnDuringLedgerWriteClosesOnlyItsOwnAttemptAndTurn() async throws {
        let option = try await configuredRecipient()
        let review = try await CoordinatorPhoneAction.prepare(request, to: option, settings: settings, store: store)
        let id = review.route.conversationID
        let first = try await store.appendMessage(role: "user", text: request, conversationID: id,
                                                  sourceDevice: "iphone", status: "sending")
        let sibling = try await store.appendMessage(role: "user", text: "Another turn", conversationID: id,
                                                    sourceDevice: "iphone", status: "sending")
        let attempt = await store.beginGatewayAttempt(draft: GatewayAttemptDraft(
            attemptID: UUID(), conversationID: id, userMessageID: first.id,
            gatewayRef: option.ref, origin: .quickCapture, inputMode: .voice
        ))
        XCTAssertNotNil(attempt)
        await settings.setCoordinatorProfile(CoordinatorProfile(), for: office)
        let current = await review.isCurrent(settings: settings)
        XCTAssertFalse(current)
        await BackgroundRemoteAgent.settleUnsentTurn(userMessageID: first.id, attempt: attempt,
                                                     completedAt: Date(), store: store)
        let attempts = try await store.fetchGatewayAttempts()
        XCTAssertEqual(attempts.map(\.outcome), [.cancelled])
        let messages = try await store.fetchMessages(for: id)
        XCTAssertEqual(messages.first { $0.id == first.id }?.status, "failed")
        XCTAssertEqual(messages.first { $0.id == sibling.id }?.status, "sending")
    }

    private final class Audio: SpeakEngine, RecordingExclusivityAuthority {
        var isActivelyRecording = false
        var carActive = false
        let bus = SpeechExclusivity()
        var activations = 0
        var deactivations = 0
        var utterances = [String]()
        var cancellations = 0
        var onSpeak: (() -> Void)?
        var activity: (@MainActor @Sendable (SpeechActivity) -> Void)?
        var terminal: (@MainActor @Sendable (SpeakTerminal) -> Void)?

        func speak(_ text: String, sanitize: Bool,
                   onStateChange: (@MainActor @Sendable (SpeechActivity) -> Void)?,
                   completion: @escaping @MainActor @Sendable (SpeakTerminal) -> Void) {
            utterances.append(text)
            activity = onStateChange
            terminal = completion
            onSpeak?()
        }

        func pause() {}
        func resume() {}
        func cancel() { cancellations += 1 }

        func speaker() -> CoordinatorPromptSpeaker {
            bus.register(recordingAuthority: self)
            return CoordinatorPromptSpeaker(
                engine: self, bus: bus, carActive: { self.carActive },
                activate: { self.activations += 1 }, deactivate: { self.deactivations += 1 }
            )
        }
    }

    func testSpokenQuestionUsesOnePlaybackAndReportsActualFallback() async {
        let audio = Audio()
        let speaker = audio.speaker()
        audio.onSpeak = { [weak audio] in
            audio?.activity?(.startedPlaying)
            audio?.activity?(.fallbackStarted)
            audio?.terminal?(.finished)
            audio?.terminal?(.incomplete)
        }
        let heard = await speaker.speak("Office or Home?")
        XCTAssertTrue(heard)
        XCTAssertTrue(speaker.usedFallback)
        XCTAssertEqual(audio.utterances, ["Office or Home?"])
        XCTAssertEqual(audio.activations, 1)
        XCTAssertEqual(audio.deactivations, 1)
        XCTAssertEqual(audio.cancellations, 0)
    }

    func testMicAndCarPlaySuppressPlaybackBeforeActivation() async {
        let audio = Audio()
        let speaker = audio.speaker()
        audio.isActivelyRecording = true
        let duringMic = await speaker.speak("Office or Home?")
        XCTAssertFalse(duringMic)
        audio.isActivelyRecording = false
        audio.carActive = true
        let duringCar = await speaker.speak("Office or Home?")
        XCTAssertFalse(duringCar)
        XCTAssertEqual(audio.activations, 0)
        XCTAssertTrue(audio.utterances.isEmpty)
    }

    func testPreemptionSettlesBeforeNewSpeakerAndIgnoresLateCallbacks() async {
        let audio = Audio()
        let speaker = audio.speaker()
        audio.onSpeak = { [weak audio] in
            audio?.activity?(.startedPlaying)
            audio?.bus.claim(nil)
            XCTAssertEqual(audio?.deactivations, 1)
            audio?.activity?(.fallbackStarted)
            audio?.terminal?(.finished)
        }
        let heard = await speaker.speak("Office or Home?")
        XCTAssertFalse(heard)
        XCTAssertFalse(speaker.usedFallback)
        XCTAssertEqual(audio.cancellations, 1)
        XCTAssertEqual(audio.deactivations, 1)
    }

    func testStalledPromptAndCancelledShortcutBothReturnWithoutEngineCompletion() async {
        let stalled = Audio()
        let timeout = CoordinatorVoicePrompt(engine: stalled)
        let heard = await timeout.play("Office or Home?", timeout: .milliseconds(5))
        XCTAssertFalse(heard)
        XCTAssertEqual(stalled.cancellations, 1)

        let cancelled = Audio()
        let speaker = cancelled.speaker()
        let playing = expectation(description: "Prompt has reached the configured engine")
        cancelled.onSpeak = { playing.fulfill() }
        let task = Task { await speaker.speak("Office or Home?") }
        await fulfillment(of: [playing], timeout: 1)
        task.cancel()
        let completed = await task.value
        XCTAssertFalse(completed)
        XCTAssertEqual(cancelled.cancellations, 1)
        XCTAssertEqual(cancelled.deactivations, 1)
    }
}
#endif
