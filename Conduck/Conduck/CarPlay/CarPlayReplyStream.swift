// SPDX-License-Identifier: Apache-2.0

// A CarPlay response has two independent terminals. A voice can fail before
// the answer is saved, and a saved reply can precede the end of playback.
// Neither alone lets the microphone re-arm. Keep both latches scoped to this
// reply so a late callback can never complete a replacement session.

#if os(iOS)
import Foundation

@MainActor
final class CarPlayReplyStream {
    typealias FirstAudio = @MainActor @Sendable () -> Void
    typealias Completion = @MainActor @Sendable (SpeakTerminal) -> Void
    typealias Start = @MainActor (@escaping FirstAudio, @escaping Completion) -> ReplySpeechStream

    private var segmenter = ReplySpeechSegmenter()
    private var speech: ReplySpeechStream?
    private var playback: SpeakTerminal?
    private var onSaved: Completion?
    private var sealed = false
    private let start: Start
    private let onFirstAudio: FirstAudio

    init(start: @escaping Start, onFirstAudio: @escaping FirstAudio) {
        self.start = start
        self.onFirstAudio = onFirstAudio
    }

    func append(_ delta: String) {
        guard !sealed, playback == nil else { return }
        let sentences = segmenter.append(delta)
        guard !sentences.isEmpty else { return }
        if speech == nil {
            speech = start(onFirstAudio) { [weak self] terminal in
                self?.playback = terminal
                self?.settleIfReady()
            }
        }
        for sentence in sentences { speech?.append(sentence) }
    }

    /// False means no sentence was offered to a voice. Use ordinary whole
    /// reply playback then, including the car's all-emoji "Done." cue.
    func finish(_ reply: String, completion: @escaping Completion) -> Bool {
        guard !sealed else { return true }
        sealed = true
        guard let speech else { return false }
        onSaved = completion
        if playback == nil {
            do {
                for sentence in try segmenter.finish(reply) { speech.append(sentence) }
                speech.finish()
            } catch {
                // Inconsistent prefix: no safe way to replay or guess a tail.
                speech.fail()
            }
        }
        settleIfReady()
        return true
    }

    func cancel() {
        sealed = true
        onSaved = nil
        speech?.cancel()
    }

    private func settleIfReady() {
        guard let playback, let onSaved else { return }
        self.onSaved = nil
        onSaved(playback)
    }
}
#endif
