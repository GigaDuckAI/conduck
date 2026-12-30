// SPDX-License-Identifier: Apache-2.0

// A short answer can fit inside the same authenticated shortcut. This is
// an observer of a normal background delivery. Its deadline stops waiting
// for speech only. It cannot stop, retry or acknowledge the gateway request.
// Late replies still land in the chat and follow normal notification policy.

#if os(iOS)
import UIKit

@MainActor
final class CoordinatorReplyReadout {
    static let shared = CoordinatorReplyReadout()

    struct Invocation {
        let replyID = UUID()
        fileprivate let started = ContinuousClock.now
        fileprivate let delivery = AsyncStream<UUID>.makeStream(bufferingPolicy: .bufferingOldest(1))
    }

    /// The speech engine takes the snapshot that just passed the second
    /// permission check. A later selection cannot redirect this reply to a
    /// different cloud account or an edited custom endpoint.
    struct ApprovedVoice: TTSSnapshotResolving {
        let value: TTSSnapshot
        func activeTTSSnapshot() async -> TTSSnapshot { value }
        func markAppleVoiceUnavailable(_ pick: AppleVoicePick) {
            LiveTTSSnapshotResolver().markAppleVoiceUnavailable(pick)
        }
    }

    typealias Voice = @MainActor () async -> TTSSnapshot?
    typealias Read = @MainActor (UUID, UUID) async -> String?
    typealias Speak = @MainActor (String, ApprovedVoice, Duration) async -> CoordinatorShortcutCard.Playback

    private let defaults: any DefaultsStore
    private let waitLimit: Duration
    private let budget: Duration
    private var current: Invocation?
    private var speaking: UUID?
    private static let spokenReplyIDsPreference = "coordinator.voice.spokenReplies.v1"

    init(defaults: any DefaultsStore = SettingsDependencies.processDefault.defaults,
         waitLimit: Duration = .seconds(5), budget: Duration = .seconds(22)) {
        self.defaults = defaults
        self.waitLimit = waitLimit
        self.budget = budget
    }

    func begin() -> Invocation {
        current?.delivery.continuation.finish()
        let next = Invocation()
        current = next
        return next
    }

    func isCurrent(_ invocation: Invocation) -> Bool {
        !Task.isCancelled && current?.replyID == invocation.replyID
    }

    func end(_ invocation: Invocation) {
        invocation.delivery.continuation.finish()
        if current?.replyID == invocation.replyID { current = nil }
    }

    /// The durable writer emits only IDs. No reply is buffered in memory
    /// awaiting a listener. A dead process has no active invocation.
    func landed(replyID: UUID, conversationID: UUID) {
        guard let current, current.replyID == replyID else { return }
        current.delivery.continuation.yield(conversationID)
        current.delivery.continuation.finish()
    }

    /// A tap takes priority over an outstanding wait. If this particular
    /// reply is playing or already finished, opening it should be quiet.
    /// Keep a bounded, device-local ring of opaque IDs for a cold tap.
    func openedNotification(replyID: UUID?) -> Bool {
        if let replyID, speaking == replyID { return true }
        if speaking != nil { CoordinatorPhoneAction.stopSpeaking() }
        if let current { end(current) }
        return replyID.map { heard.contains($0.uuidString) } ?? false
    }

    private var heard: [String] {
        defaults.stringArray(forKey: Self.spokenReplyIDsPreference) ?? []
    }

    static func approvedVoice() async -> TTSSnapshot? {
        guard UIApplication.shared.isProtectedDataAvailable,
              !CarPlayRecordingService.anySessionActive,
              await SettingsManager.shared.coordinatorSpeaksShortReplies() else { return nil }
        let value = await LiveTTSSnapshotResolver().activeTTSSnapshot()
        return value.keyState == .unreadable ? nil : value
    }

    private static func sameVoice(_ a: TTSSnapshot, _ b: TTSSnapshot) -> Bool {
        a.providerID == b.providerID && a.voice == b.voice && a.customModel == b.customModel
            && a.appleVoice == b.appleVoice && a.apiKey == b.apiKey && a.keyState == b.keyState
            && a.customConfig?.url == b.customConfig?.url && a.customConfig?.model == b.customConfig?.model
            && a.customConfig?.auth == b.customConfig?.auth
            && a.customConfig?.certFingerprint == b.customConfig?.certFingerprint
    }

    /// No arbitrary prefix, synthesis request for a long answer, or second
    /// model to generate a spoken summary. Keep enough time for a complete
    /// brief response even if the configured voice needs an Apple fallback.
    func read(_ invocation: Invocation, conversationID: UUID, approved: TTSSnapshot,
              voice: Voice = { await CoordinatorReplyReadout.approvedVoice() },
              load: Read = { id, owner in
                  guard let message = try? await ConversationStore.shared.fetchMessage(id: id, in: owner),
                        message.role == "agent" else { return nil }
                  return message.text
              },
              speak: Speak = { text, selected, timeout in
                  let finished = await CoordinatorPhoneAction.speak(text, snapshot: selected, timeout: timeout)
                  if !finished { return .silent }
                  return CoordinatorPhoneAction.usedFallback ? .apple : .normal
              }) async -> CoordinatorShortcutCard.Playback? {
        guard isCurrent(invocation) else { return nil }
        let remaining = budget - invocation.started.duration(to: .now)
        let wait = min(waitLimit, remaining - .seconds(10))
        guard wait > .zero else { return nil }
        let latest = ContinuousClock.now.advanced(by: wait)
        let deadline = Task {
            do { try await Task.sleep(for: wait) } catch { return }
            invocation.delivery.continuation.finish()
        }
        defer { deadline.cancel() }
        var events = invocation.delivery.stream.makeAsyncIterator()
        guard await events.next() == conversationID, ContinuousClock.now <= latest, isCurrent(invocation),
              let text = await load(invocation.replyID, conversationID), isCurrent(invocation),
              text.utf8.count <= 132, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !ReplyLengthClassifier.containsFencedCode(text),
              let live = await voice(), Self.sameVoice(approved, live), isCurrent(invocation) else { return nil }
        let playback = min(Duration.seconds(14), budget - invocation.started.duration(to: .now))
        guard playback >= .seconds(9) else { return nil }
        speaking = invocation.replyID
        defer { if speaking == invocation.replyID { speaking = nil } }
        let outcome = await speak(text, ApprovedVoice(value: live), playback)
        if outcome != .silent {
            defaults.set(Array((heard + [invocation.replyID.uuidString]).suffix(32)), forKey: Self.spokenReplyIDsPreference)
        }
        return outcome
    }
}
#endif
