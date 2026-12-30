// SPDX-License-Identifier: Apache-2.0

// The Coordinator shortcut may start a task or resume a specific answer
// in the main Coordinator chat. Neither changes the ordinary Shortcut's
// quick-capture pointer or retry recording. Speaking a prompt and reading
// a completed answer require separate device-local preferences.

#if os(iOS)
import AVFoundation
import Foundation

@MainActor
enum CoordinatorPhoneAction {
    static private(set) var usedFallback = false
    private static var currentPrompt: CoordinatorPromptSpeaker?

    static func send(
        _ text: String, to recipient: CoordinatorVoiceOption, resuming task: CoordinatorTaskRef? = nil,
        automatic: Bool = false, expectedStamp: Data? = nil, replyID: UUID? = nil
    ) async throws -> UUID {
        stopSpeaking()
        let review = try await prepare(
            text, to: recipient, resuming: task, automatic: automatic, expectedStamp: expectedStamp,
            replyID: replyID
        )
        do {
            return try await ConverseIntent.runConverseHop(userText: text, capture: .coordinator(review))
        } catch {
            if task == nil {
                try? await review.store.discardEmptyCoordinatorTask(id: review.route.conversationID)
            }
            if case ConversationStore.CoordinatorStoreError.staleTask = error {
                throw CoordinatorVoiceProblem.changed
            }
            throw error
        }
    }

    /// Ephemeral. Never encode the roster, which includes credentials. Capture
    /// it again before appending, and after the background sender's asynchronous
    /// preparation, so even a changed pin, role or entitlement closes the send.
    struct Review: Sendable {
        let route: SharedInboxRouting.Resolved
        let text: String
        let task: CoordinatorTaskRef?
        let seal: String
        let replyID: UUID?
        fileprivate let roster: CoordinatorRoster
        fileprivate let store: ConversationStore

        /// Before append the selected reply must still be the tip of this
        /// task. Afterwards only our own pending turn may follow that reply.
        @MainActor
        func isCurrent(afterAppending messageID: UUID? = nil, settings: SettingsManager = .shared) async -> Bool {
            let group = ConversationRecord.coordinatorHomeID
            let backend = route.ref.rawString
            if let messageID {
                guard await CoordinatorTasks.isCurrent(
                    task, afterAppending: messageID, to: route.conversationID,
                    in: group, backend: backend, store: store
                ) else { return false }
            } else if let task {
                guard task.conversationID == route.conversationID,
                      await CoordinatorTasks.isCurrent(task, in: group, backend: backend, store: store)
                else { return false }
            } else {
                guard let row = try? await store.fetchConversation(id: route.conversationID),
                      row.coordinatorID == group, row.coordinatorSeal == seal, row.backend == backend,
                      let messages = try? await store.fetchMessages(for: row.id, newestLimit: 1),
                      messages.isEmpty else { return false }
            }
            let current = await settings.coordinatorRoster()
            return !Task.isCancelled && roster.stillMatches(current)
        }
    }

    static func prepare(
        _ text: String, to recipient: CoordinatorVoiceOption,
        resuming task: CoordinatorTaskRef? = nil, automatic: Bool = false, expectedStamp: Data? = nil,
        replyID: UUID? = nil,
        settings: SettingsManager = .shared, store: ConversationStore = .shared
    ) async throws -> Review {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= CoordinatorClient.maxTextBytes else {
            throw CoordinatorClientError.invalidInput
        }
        let roster = await settings.coordinatorRoster()
        guard roster.issue == nil, let token = roster.token, let candidate = roster.eligible.first(where: {
            CoordinatorVoiceOption(candidate: $0) == recipient
        }) else { throw AppError.remoteAgentNotConfigured }
        guard !automatic || (roster.automatic && expectedStamp != nil) else {
            throw CoordinatorVoiceProblem.changed
        }
        if let expectedStamp {
            let options = roster.eligible.compactMap(CoordinatorVoiceOption.init(candidate:))
            guard options.count == roster.eligible.count,
                  try CoordinatorConsultation.stamp(options, roster: roster, token: token) == expectedStamp
            else { throw CoordinatorVoiceProblem.changed }
        }
        try Task.checkCancellation()
        // Resolve an explicit row only. A miss cannot turn into a fresh
        // task or leak into the ordinary quick-capture conversation.
        let group = ConversationRecord.coordinatorHomeID
        let id = task?.conversationID ?? UUID()
        let seal = CoordinatorTasks.seal(id: id, destination: recipient.destination)
        if let task {
            guard task.seal == seal,
                  await CoordinatorTasks.isCurrent(task, in: group, backend: recipient.ref, store: store)
            else { throw CoordinatorVoiceProblem.changed }
        } else {
            _ = try await store.createConversation(id: id, backend: recipient.ref,
                                                   coordinatorID: group, coordinatorSeal: seal)
        }
        do {
            let route = try await SharedInboxRouting.resolveOrMint(
                overrideConversationID: id,
                settings: settings, store: store, awaitAccess: {}
            )
            guard route.snapshot.hasSameDispatchDestination(as: candidate.snapshot) else {
                throw AppError.remoteAgentNotConfigured
            }
            return Review(route: route, text: text, task: task, seal: seal, replyID: replyID,
                          roster: roster, store: store)
        } catch {
            if task == nil { try? await store.discardEmptyCoordinatorTask(id: id) }
            throw error
        }
    }

    static func stopSpeaking() {
        currentPrompt?.stopForSpeechExclusivity()
        currentPrompt = nil
    }

    static func speak(_ text: String, snapshot: TTSSnapshotResolving? = nil,
                      timeout: Duration = .seconds(14)) async -> Bool {
        stopSpeaking()
        usedFallback = false
        // Keep enough of the Shortcut's deadline available for the built-in
        // voice if the chosen cloud synthesizer never returns any audio.
        let speaker = CoordinatorPromptSpeaker(
            engine: ReplyVoice(snapshot: snapshot, firstAudioTimeout: .seconds(4)), timeout: timeout
        )
        currentPrompt = speaker
        let finished = await speaker.speak(text)
        guard currentPrompt === speaker else { return false }
        currentPrompt = nil
        usedFallback = speaker.usedFallback
        return finished
    }
}

/// A preempting microphone or chat takes the same audio session. Release it
/// synchronously on preemption so a late callback cannot silence the new owner.
@MainActor
final class CoordinatorPromptSpeaker: SpeechExclusivityParty {
    private let prompt: CoordinatorVoicePrompt
    private let bus: SpeechExclusivity
    private let carActive: @MainActor () -> Bool
    private let activate: @MainActor () throws -> Void
    private let deactivate: @MainActor () throws -> Void
    private let timeout: Duration
    private var consumed = false
    private var holdsSession = false
    private var interruption: NSObjectProtocol?
    var usedFallback: Bool { prompt.usedFallback }

    init(
        engine: any SpeakEngine,
        bus: SpeechExclusivity? = nil,
        carActive: @escaping @MainActor () -> Bool = { CarPlayRecordingService.anySessionActive },
        activate: @escaping @MainActor () throws -> Void = { try SpokenAudioSession.configureAndActivate() },
        deactivate: @escaping @MainActor () throws -> Void = { try SpokenAudioSession.deactivate() },
        timeout: Duration = .seconds(14)
    ) {
        self.prompt = CoordinatorVoicePrompt(engine: engine)
        self.bus = bus ?? .shared
        self.carActive = carActive
        self.activate = activate
        self.deactivate = deactivate
        self.timeout = timeout
    }

    func speak(_ text: String) async -> Bool {
        guard !consumed, !Task.isCancelled, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !carActive(), bus.claimForAutoSpeak(self) else { return false }
        consumed = true
        do { try activate() } catch { return false }
        holdsSession = true
        defer { releaseSession() }
        bus.register(self)
        interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            MainActor.assumeIsolated { self?.stopForSpeechExclusivity() }
        }
        return await prompt.play(text, timeout: timeout)
    }

    func stopForSpeechExclusivity() {
        prompt.cancel()
        releaseSession()
    }

    private func releaseSession() {
        guard holdsSession else { return }
        holdsSession = false
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        if !carActive() { try? deactivate() }
    }
}
#endif
