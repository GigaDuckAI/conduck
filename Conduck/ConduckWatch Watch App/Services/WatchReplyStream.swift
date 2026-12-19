// SPDX-License-Identifier: Apache-2.0

// One opt-in foreground POST. The preview is volatile and bounded. Speech
// consumes the original deltas independently, gated by the visible matching
// thread. Once the thread takes ownership, neither failure nor final delivery
// may start the reply again. Only the completed JSON reaches the store.

import Foundation

@MainActor
@Observable
final class WatchReplyStream {
    struct Options: Equatable {
        let showText: Bool
        let speak: Bool
    }

    let conversationID: UUID
    let messageID = UUID()
    let userMessageID: UUID
    let deliveryAttemptID: UUID
    let options: Options
    let fingerprint: String?
    private(set) var preview = ""
    private(set) var speechReady = false
    private(set) var claimedSpeech = false
    private(set) var detached = false
    private(set) var cancelled = false

    @ObservationIgnored private var parser = ConverseEventStream()
    @ObservationIgnored private var isEventStream = false
    @ObservationIgnored private var failedParsing = false
    @ObservationIgnored private var receivedText = false
    @ObservationIgnored private var segmenter = ReplySpeechSegmenter()
    @ObservationIgnored private var queued: [String] = []
    @ObservationIgnored private var voice: ReplySpeechStream?
    @ObservationIgnored private var transport: URLSessionTask?
    @ObservationIgnored private var pendingPreview = ""
    @ObservationIgnored private var previewBytes = 0
    @ObservationIgnored private var refresh: Task<Void, Never>?

    init(conversationID: UUID, userMessageID: UUID, deliveryAttemptID: UUID,
         options: Options, fingerprint: String? = nil) {
        self.conversationID = conversationID
        self.userMessageID = userMessageID
        self.deliveryAttemptID = deliveryAttemptID
        self.options = options
        self.fingerprint = fingerprint
    }

    func endRecovery() {
        ForegroundReplyRecovery.shared.end(messageID: userMessageID, deliveryAttemptID: deliveryAttemptID)
    }

    func attach(_ task: URLSessionTask) {
        transport = task
        if cancelled { task.cancel() }
    }

    /// The composer's explicit Stop owns the request. Wrist dim and
    /// navigation only release audio. A POST already on the wire is never
    /// sent again to switch sessions.
    func detachSpeech() {
        detached = true
        speechReady = false
        queued.removeAll()
        voice?.cancel()
        voice = nil
    }

    func cancel() {
        cancelled = true
        transport?.cancel()
        fail()
    }

    /// True asks the delegate to close this connection immediately. A
    /// gateway may continue sending keepalives long after [DONE].
    func receive(_ data: Data) -> Bool {
        guard !cancelled, !failedParsing, !parser.receivedDone else { return true }
        isEventStream = true
        do {
            if let delta = try parser.append(data) {
                receivedText = true
                if options.showText { updatePreview(delta) }
                if options.speak && !detached {
                    for sentence in segmenter.append(delta) {
                        if let voice { voice.append(sentence) }
                        else {
                            queued.append(sentence)
                            speechReady = true
                        }
                    }
                }
            }
            return parser.receivedDone
        } catch {
            failedParsing = true
            fail()
            return true
        }
    }

    private func updatePreview(_ delta: String) {
        let remaining = 8 * 1024 - previewBytes
        guard remaining > 0 else { return }
        if delta.utf8.count <= remaining {
            previewBytes += delta.utf8.count
            pendingPreview += delta
        } else {
            // A preview cut must never manufacture a replacement character
            // in the middle of a multi-byte scalar. The stored text is whole.
            previewBytes += remaining
            var end = delta.utf8.index(delta.utf8.startIndex, offsetBy: remaining)
            while end.samePosition(in: delta.unicodeScalars) == nil {
                end = delta.utf8.index(before: end)
            }
            pendingPreview += String(delta.unicodeScalars[..<end]) + "…"
        }
        guard refresh == nil else { return }
        refresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.preview = ReplySanitizer.livePreview(self.pendingPreview)
            self.refresh = nil
        }
    }

    /// Called only by the active thread. Re-entering or switching views
    /// doesn't let a second speaker claim the first speaker's sentences.
    func claimSpeech(for id: UUID, active: Bool, using speaker: ThreadSpeaker) {
        guard active, !detached, id == conversationID, speechReady, !claimedSpeech, !cancelled,
              let voice = speaker.beginStream(messageID: messageID) else { return }
        self.voice = voice
        claimedSpeech = true
        speechReady = false
        for sentence in queued { voice.append(sentence) }
        queued.removeAll()
    }

    func fail() {
        refresh?.cancel()
        refresh = nil
        preview = ""
        pendingPreview = ""
        speechReady = false
        queued.removeAll()
        voice?.fail()
    }

    /// Called after the final response has landed in the conversation.
    /// A JSON-only server or an inactive thread leaves the ordinary arrival
    /// mailbox in charge. A paused or superseded stream never re-arms it.
    func landed(_ reply: String) {
        refresh?.cancel()
        speechReady = false
        guard let voice, !cancelled else { return }
        do {
            for sentence in try segmenter.finish(reply) { voice.append(sentence) }
            voice.finish()
        } catch {
            voice.fail()
        }
    }

    /// A local close after [DONE] is distinct from user Stop and from a
    /// broken connection. The shared parser has the final say on the body.
    func resolve(body: Data?, error: Error?) -> (body: Data?, error: Error?) {
        transport = nil
        if cancelled { return (nil, URLError(.cancelled)) }
        guard isEventStream else { return (body, error) }
        let afterDone = parser.endedBeforeClose(error)
        if failedParsing {
            return (nil, receivedText ? AppError.remoteAgentStreamInterrupted : AppError.remoteAgentInvalidResponse)
        }
        if let error, !afterDone {
            return (nil, parser.interrupted(by: error) ? AppError.remoteAgentStreamInterrupted : error)
        }
        do {
            return (try parser.finish(), nil)
        } catch {
            return (nil, error)
        }
    }
}
