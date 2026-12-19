// SPDX-License-Identifier: Apache-2.0

// One spoken reply fed by a live gateway. The caller supplies only complete,
// already sanitized speech and seals the input after validating the reply.
// The engine owns its session and watchdogs for this entire interval, even
// when playback catches up and there is temporarily nothing left to say.
// A stream handle belongs to one turn. Stale handles cannot address a new one.

import Foundation

@MainActor
protocol StreamingSpeakEngine: SpeakEngine {
    func beginStream(
        onStateChange: (@MainActor @Sendable (SpeechActivity) -> Void)?,
        completion: @escaping @MainActor @Sendable (SpeakTerminal) -> Void
    ) -> ReplySpeechStream
}

@MainActor
final class ReplySpeechStream {
    private var start: (@MainActor (String) -> Void)?
    private var stop: (@MainActor () -> Void)?
    private var completion: (@MainActor @Sendable (SpeakTerminal) -> Void)?
    private var cloud: SpeechChunkQueue?
    private var playApple: (@MainActor (String) -> Void)?
    private var pending = ""
    private var applePlaying = false
    private var paused = false
    private var sealed = false

    /// Direct cancellation of this handle also retires its thread's UI state.
    /// Engine cancellation during supersession is already owned by that UI.
    var onCancel: (@MainActor () -> Void)?
    /// A listener may tap while the model is still thinking. Delay the
    /// phone's playback session until the first speakable sentence arrives.
    var prepareAudio: (@MainActor () -> Bool)?
    var isActive: Bool { completion != nil }

    init(
        start: @escaping @MainActor (String) -> Void,
        stop: @escaping @MainActor () -> Void,
        completion: @escaping @MainActor @Sendable (SpeakTerminal) -> Void
    ) {
        self.start = start
        self.stop = stop
        self.completion = completion
    }

    func append(_ spoken: String) {
        guard isActive, !sealed else { return }
        let text = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let cloud {
            cloud.append(text)
            return
        }
        if !pending.isEmpty { pending += " " }
        pending += text
        if let start {
            self.start = nil
            guard prepareAudio?() != false else { return cancel() }
            prepareAudio = nil
            start(text)
        }
        advanceApple()
    }

    /// Only a validated end and fully drained playback can finish the turn.
    /// An empty input never counts as delivery.
    func finish() {
        guard isActive, !sealed else { return }
        sealed = true
        if start != nil {
            fail()
        } else if let cloud {
            cloud.finishInput()
        } else {
            advanceApple()
        }
    }

    /// A broken connection discards everything in flight, including audio
    /// already prepared for the next sentence. Never replay a spoken prefix.
    func fail() { settle(.incomplete) }

    /// The caller is abandoning the turn. No completion or automatic restart.
    func cancel() { settle(nil) }

    func pause() { paused = true }
    func resume() {
        paused = false
        advanceApple()
    }

    /// Engine-side teardown on supersede. Detach all callbacks before
    /// stopping players, so even a synchronous delegate cannot re-enter.
    func invalidate() {
        completion = nil
        stop = nil
        onCancel = nil
        prepareAudio = nil
        start = nil
        playApple = nil
        pending = ""
        cloud?.cancel()
        cloud = nil
    }

    private func settle(_ terminal: SpeakTerminal?) {
        guard let completion else { return }
        let stop = self.stop
        let cancelled = onCancel
        invalidate()
        stop?()
        if let terminal { completion(terminal) }
        else { cancelled?() }
    }

    /// The engine keeps this same queue for pause/resume and the wrist's
    /// playback truth check. Subsequent sentences join its bounded lookahead.
    func useCloud(
        policy: SpeechSegmentationPolicy,
        fetch: @escaping @MainActor (Int, String) async throws -> Data,
        players: ChunkPlayerProviding,
        seamStallTimeout: Duration?,
        onFirstAudio: @escaping @MainActor () -> Void,
        onFallback: @escaping @MainActor () -> Void
    ) -> SpeechChunkQueue? {
        guard isActive, cloud == nil, playApple == nil else { return nil }
        let initial = pending.isEmpty ? [] : SpeechSegmenter.segments(for: pending, policy: policy)
        pending = ""
        let queue = SpeechChunkQueue(
            segments: initial,
            streamPolicy: policy,
            fetch: fetch,
            players: players,
            seamStallTimeout: seamStallTimeout,
            onFirstAudio: onFirstAudio,
            onFinished: { [weak self] in self?.settle(.finished) },
            onInterrupted: { [weak self] in self?.fail() },
            onFallback: { _, _ in onFallback() }
        )
        cloud = queue
        if paused { queue.pause() }
        if sealed { queue.finishInput() }
        else { queue.start() }
        return queue
    }

    /// Apple remains the voice for the rest of the turn once selected.
    /// This also handles a timeout while awaiting the voice snapshot.
    func useApple(_ play: @escaping @MainActor (String) -> Void) {
        guard isActive, playApple == nil else { return }
        if let cloud {
            pending = cloud.unplayedText
            cloud.cancel()
            self.cloud = nil
        }
        playApple = play
        advanceApple()
    }

    /// Called by the engine's Apple delegate or its watchdog. A successful
    /// utterance can leave the turn open while the next sentence arrives.
    func playbackEnded(_ terminal: SpeakTerminal) {
        guard isActive else { return }
        guard terminal == .finished else { return fail() }
        guard applePlaying else { return }
        applePlaying = false
        advanceApple()
    }

    private func advanceApple() {
        guard isActive, let playApple, !applePlaying else { return }
        if pending.isEmpty {
            if sealed { settle(.finished) }
        } else if !paused {
            // Coalesce whatever arrived under the previous utterance. This
            // lets the synth pace the sentences within each batch itself.
            let text = pending
            pending = ""
            applePlaying = true
            playApple(text)
        }
    }
}
