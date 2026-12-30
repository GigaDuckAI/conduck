// SPDX-License-Identifier: Apache-2.0

// Coordinator accepts text from Shortcuts. Its questions never enter the
// recording, relay or deferred STT queues. A freshly authorized task uses
// the normal wrist-to-gateway upload, bound to the reviewed configuration.

import Foundation
import WatchKit

@MainActor
enum CoordinatorWatchAction {
    static func send(
        _ text: String, to recipient: CoordinatorVoiceOption, resuming task: CoordinatorTaskRef? = nil,
        automatic: Bool = false, expectedStamp: Data? = nil, fromComposer: Bool = false
    ) async throws -> UUID {
        stopSpeaking()
        // The session has just verified the roster and automatic mode with
        // the phone. The wrist must still match its own destination at POST.
        guard !automatic || expectedStamp?.count == 32 else { throw CoordinatorVoiceProblem.changed }
        return try await WatchRecordingService.shared.sendCoordinatorDraft(
            text, to: recipient, resuming: task, fromComposer: fromComposer
        )
    }

    /// A task can be opened as an ordinary bound conversation. Match both
    /// the row and live configuration again after each asynchronous step.
    /// Unrelated direct chats need no extra reads.
    static func directGate(
        for row: ConversationRecord, store: ConversationStore, settings: WatchSettingsReader
    ) -> (@MainActor () async -> Bool)? {
        guard row.coordinatorID != nil || row.coordinatorSeal != nil else { return nil }
        return {
            guard !Task.isCancelled, let current = try? await store.fetchConversation(id: row.id),
                  current.backend == row.backend, current.coordinatorID == row.coordinatorID,
                  current.coordinatorSeal == row.coordinatorSeal else { return false }
            return !Task.isCancelled && settings.directConfig(for: current) != nil
        }
    }

    /// Only the selected task contributes history. Never change where
    /// ordinary GigaAction sends the next capture. Closure ownership is
    /// scoped to the enqueue, never persisted in the background task.
    @MainActor
    struct Delivery {
        let recipient: CoordinatorVoiceOption
        let settings: WatchSettingsReader
        let text: String
        let conversationID: UUID
        let messageID: UUID
        let task: CoordinatorTaskRef?
        let history: ConverseRequest.AssembledPriorTurns
        let fileLane: (ready: Bool, laneID: String?, returnCapable: Bool)
        let inputMode: GatewayInputMode
        let store: ConversationStore
        let ownsTurn: @MainActor () -> Bool

        func canDispatch() -> Bool {
            !Task.isCancelled && ownsTurn() && settings.coordinatorConfig(for: recipient) != nil
                && settings.remoteAgentFileLane(for: recipient.ref) == fileLane
        }

        func isCurrent() async -> Bool {
            guard await CoordinatorTasks.isCurrent(
                task, afterAppending: messageID, to: conversationID, in: ConversationRecord.coordinatorHomeID,
                backend: recipient.ref, store: store
            ) else { return false }
            return canDispatch()
        }

        func enqueue() async throws {
            guard let config = settings.coordinatorConfig(for: recipient) else {
                throw AppError.remoteAgentNotConfigured
            }
            try await WatchAudioUploader.shared.uploadConverse(
                ref: recipient.ref, url: config.url, token: config.token,
                authScheme: config.authScheme, model: config.model,
                priorTurns: history.turns, priorTurnShape: history.shape,
                newUserText: text, conversationID: conversationID, userMessageID: messageID,
                inputMode: inputMode, stampsActiveConversation: false,
                coordinatorGate: { await isCurrent() }
            )
        }
    }

    /// There is no message bubble for a question. The Shortcut can still
    /// report the same fallback marker as the thread's speech control.
    static private(set) var usedFallback = false
    private static var currentPrompt: (prompt: CoordinatorVoicePrompt, engine: WatchReplySpeaker)?

    static func stopSpeaking() {
        currentPrompt?.prompt.cancel()
        currentPrompt = nil
    }

    static func stopSpeakingIfReplaced(by engine: WatchReplySpeaker) {
        guard let currentPrompt, currentPrompt.engine !== engine else { return }
        stopSpeaking()
    }

    static func wristLowered() {
        guard currentPrompt != nil, !WatchReplySpeaker.outputRouteSurvivesDim else { return }
        stopSpeaking()
    }

    static func speak(_ text: String, matching stamp: Data?) async -> Bool {
        stopSpeaking()
        usedFallback = false
        guard let stamp else { return false }
        // A shorter first-audio budget gives the existing built-in fallback
        // time to speak before the Shortcut's overall prompt deadline.
        let engine = WatchReplySpeaker(firstAudioTimeout: .seconds(4), coordinatorVoiceStamp: stamp)
        let prompt = CoordinatorVoicePrompt(engine: engine)
        currentPrompt = (prompt, engine)
        // A foreground Shortcut can still be inactive on a cold launch.
        // Claim nothing until the wrist is ready, and abandon a superseded
        // prompt without affecting the newer owner's engine.
        await WatchRecordingService.waitForActiveScene(maxWaitSeconds: 1, pollIntervalMs: 50)
        guard currentPrompt?.prompt === prompt else { return false }
        let ready = await CoordinatorVoiceStamp.prepare(stamp)
        guard currentPrompt?.prompt === prompt else { return false }
        guard ready, !Task.isCancelled, CoordinatorVoiceStamp.matches(stamp),
              WKApplication.shared().applicationState == .active,
              !WatchRecordingService.shared.isCapturing,
              !WatchAudioSessionCoordinator.shared.isClaimed else {
            currentPrompt = nil
            return false
        }
        let finished = await prompt.play(text)
        guard currentPrompt?.prompt === prompt else { return false }
        currentPrompt = nil
        usedFallback = prompt.usedFallback
        return finished
    }
}
