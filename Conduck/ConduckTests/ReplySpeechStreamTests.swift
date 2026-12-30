// SPDX-License-Identifier: Apache-2.0

// Exercise the real speech orchestration with controllable player delegates.
// In particular, audio and network completion can arrive in either order.
// The only thing a "started" event proves here is that playback was requested
// from the player, never what a physical listener heard.

import Observation
import XCTest
@testable import Conduck

@MainActor
final class ReplySpeechStreamTests: XCTestCase {
    private typealias Cloud = ReplyVoiceChunkingTests
    private typealias Apple = ReplyVoiceAppleVoicePickTests

    @MainActor
    private final class Events {
        var starts = 0
        var fallbacks = 0
        var terminals: [SpeakTerminal] = []

        func open(_ voice: ReplyVoice) -> ReplySpeechStream {
            voice.beginStream(onStateChange: { event in
                switch event {
                case .startedPlaying: self.starts += 1
                case .fallbackStarted: self.fallbacks += 1
                }
            }, completion: { self.terminals.append($0) })
        }
    }

    private func waitFor(_ condition: () -> Bool, line: UInt = #line) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Playback did not reach expected state", line: line)
    }

    private func cloudSnapshot() -> Apple.PickSnapshot {
        let snapshot = Apple.PickSnapshot()
        snapshot.providerID = TTSProvider.openAITTS.id
        snapshot.apiKey = "fixture"
        return snapshot
    }

    func testAppleStartsBeforeFinalAndDrainsOnlyOnceAcrossDuplicateCallbacks() async throws {
        let player = Apple.ScriptedPlayer()
        player.defaultBehavior = .speaksAndHolds
        let voice = ReplyVoice(player: player, snapshot: Apple.PickSnapshot(), outcomeLog: makeThrowawayOutcomeLog())
        let events = Events()
        let stream = events.open(voice)
        stream.append("First complete sentence.")
        await waitFor { events.starts == 1 }
        let endFirst = try XCTUnwrap(player.heldDone)
        stream.append("Second sentence.")
        stream.append("Another one.")
        XCTAssertEqual(player.voiceIDs.count, 1)
        endFirst(.finished)
        XCTAssertEqual(player.voiceIDs.count, 2, "Sentences received during speech share a batch.")
        stream.finish()
        endFirst(.finished)
        XCTAssertTrue(events.terminals.isEmpty, "A stale delegate cannot consume the next batch.")
        player.heldDone?(.finished)
        stream.finish()
        stream.fail()
        stream.append("Too late.")
        XCTAssertEqual(events.starts, 1)
        XCTAssertEqual(events.terminals, [.finished])
        XCTAssertEqual(player.voiceIDs.count, 2)
    }

    func testNaturalGapDisarmsAppleWatchdogAndPauseParksNewInput() async {
        let player = Cloud.ChunkSpeechPlayerFake()
        let voice = ReplyVoice(
            player: player, snapshot: Apple.PickSnapshot(), outcomeLog: makeThrowawayOutcomeLog(),
            appleInactivityTimeout: .milliseconds(25)
        )
        let events = Events()
        let stream = events.open(voice)
        stream.append("Hello.")
        await waitFor { player.appleTexts.count == 1 }
        try? await Task.sleep(for: .milliseconds(70))
        XCTAssertTrue(events.terminals.isEmpty)
        voice.pause()
        stream.append("Bonjour.")
        stream.finish()
        XCTAssertEqual(player.appleTexts, ["Hello."])
        voice.resume()
        XCTAssertEqual(player.appleTexts, ["Hello.", "Bonjour."])
        XCTAssertEqual(events.starts, 1)
        XCTAssertEqual(events.terminals, [.finished])
    }

    func testFailedVoicePickStaysReplacedBetweenSentences() async {
        let player = Apple.ScriptedPlayer()
        player.pickedBehavior = .finishesWithoutWords
        let snapshot = Apple.PickSnapshot()
        snapshot.pick = AppleVoicePick(identifier: "fixture-pick", locale: "en-US")
        let voice = ReplyVoice(player: player, snapshot: snapshot, outcomeLog: makeThrowawayOutcomeLog())
        let events = Events()
        let stream = events.open(voice)
        stream.append("Here is a short summary of the key decisions made today.")
        await waitFor { events.starts == 1 }
        stream.append("The next step is easy.")
        stream.finish()
        XCTAssertEqual(player.voiceIDs, ["fixture-pick", nil, nil])
        XCTAssertEqual(snapshot.marked.count, 1)
        XCTAssertEqual(events.starts, 1)
        XCTAssertEqual(events.fallbacks, 1)
        XCTAssertEqual(events.terminals, [.finished])
    }

    func testCloudPrefetchWhilePlayingAndCatchUpBeforeValidation() async throws {
        let fetcher = Cloud.RecordingChunkFetcher()
        let factory = Cloud.FakeChunkPlayerFactory()
        let snapshot = cloudSnapshot()
        let voice = ReplyVoice(
            fetcher: fetcher, player: Cloud.ChunkSpeechPlayerFake(), snapshot: snapshot,
            outcomeLog: makeThrowawayOutcomeLog(), chunkPlayers: factory
        )
        let events = Events()
        let stream = events.open(voice)
        stream.append("First.")
        await waitFor { factory.playOrder == [0] }
        snapshot.providerID = TTSProvider.appleTTS.id
        stream.append("Second.")
        await waitFor { factory.created.count == 2 }
        XCTAssertEqual(factory.playOrder, [0], "Fetch and preroll the second clip while the first plays.")
        let second = try XCTUnwrap(factory.created.last)
        XCTAssertEqual(second.prepareCount, 1)
        factory.created.first?.finish()
        XCTAssertEqual(factory.playOrder, [0, 1])
        second.finish()
        XCTAssertTrue(events.terminals.isEmpty)
        stream.append("Third.")
        await waitFor { factory.playOrder.count == 3 }
        factory.created.last?.finish()
        XCTAssertTrue(events.terminals.isEmpty)
        stream.finish()
        XCTAssertEqual(fetcher.calls.map(\.text), ["First.", "Second.", "Third."])
        XCTAssertTrue(fetcher.calls.allSatisfy { $0.providerID == TTSProvider.openAITTS.id })
        XCTAssertEqual(events.starts, 1)
        XCTAssertEqual(events.terminals, [.finished])
    }

    func testCloudCapPreservesTheVeryLastSentenceWithoutExtraRequests() async {
        let fetcher = Cloud.RecordingChunkFetcher()
        let factory = Cloud.FakeChunkPlayerFactory()
        var policy = SpeechSegmentationPolicy.standard
        policy.maxChunks = 3
        let voice = ReplyVoice(
            fetcher: fetcher, player: Cloud.ChunkSpeechPlayerFake(), snapshot: cloudSnapshot(),
            outcomeLog: makeThrowawayOutcomeLog(), chunkPolicy: policy, chunkPlayers: factory
        )
        let events = Events()
        let stream = events.open(voice)
        for i in 1...2 {
            stream.append("Sentence \(i).")
            await waitFor { factory.playOrder.count == i }
            factory.created.last?.finish()
        }
        let remaining = (3...50).map { "Sentence \($0)." }
        for text in remaining { stream.append(text) }
        stream.finish()
        await waitFor { factory.playOrder.count == 3 }
        factory.created.last?.finish()
        XCTAssertEqual(fetcher.calls.count, policy.maxChunks)
        XCTAssertEqual(fetcher.calls.last?.text, remaining.joined(separator: " "))
        XCTAssertEqual(events.terminals, [.finished])
    }

    func testCloudFailureHandsOnlyUnplayedAndFutureSentencesToApple() async {
        let fetcher = Cloud.RecordingChunkFetcher()
        fetcher.failingTexts = ["Unplayed."]
        let factory = Cloud.FakeChunkPlayerFactory()
        let player = Cloud.ChunkSpeechPlayerFake()
        let voice = ReplyVoice(
            fetcher: fetcher, player: player, snapshot: cloudSnapshot(),
            outcomeLog: makeThrowawayOutcomeLog(), chunkPlayers: factory
        )
        let events = Events()
        let stream = events.open(voice)
        stream.append("Audible.")
        await waitFor { events.starts == 1 }
        stream.append("Unplayed.")
        await waitFor { fetcher.calls.count == 2 }
        factory.created.first?.finish()
        await waitFor { player.appleTexts == ["Unplayed."] }
        stream.append("Later.")
        stream.finish()
        XCTAssertEqual(player.appleTexts, ["Unplayed.", "Later."])
        XCTAssertEqual(fetcher.calls.count, 2)
        XCTAssertEqual(events.starts, 1)
        XCTAssertEqual(events.fallbacks, 1)
        XCTAssertEqual(events.terminals, [.finished])
    }

    func testFirstAudioWatchdogIncludesInputReceivedUnderStalledFetch() async {
        let fetcher = Cloud.StallingFetcher()
        let player = Cloud.ChunkSpeechPlayerFake()
        let voice = ReplyVoice(
            fetcher: fetcher, player: player, snapshot: cloudSnapshot(),
            outcomeLog: makeThrowawayOutcomeLog(), chunkPlayers: Cloud.FakeChunkPlayerFactory(),
            firstAudioTimeout: .milliseconds(80)
        )
        let events = Events()
        let stream = events.open(voice)
        stream.append("One.")
        await waitFor { fetcher.calls == 1 }
        stream.append("Two.")
        stream.finish()
        await waitFor { !events.terminals.isEmpty }
        XCTAssertEqual(player.appleTexts, ["One. Two."])
        XCTAssertEqual(events.fallbacks, 1)
        XCTAssertEqual(events.terminals, [.finished])
    }

    func testConnectionLossStopsCloudAudioAndDiscardsPrefetchWithoutFallback() async {
        let player = Cloud.ChunkSpeechPlayerFake()
        let factory = Cloud.FakeChunkPlayerFactory()
        let voice = ReplyVoice(
            fetcher: Cloud.RecordingChunkFetcher(), player: player, snapshot: cloudSnapshot(),
            outcomeLog: makeThrowawayOutcomeLog(), chunkPlayers: factory
        )
        let events = Events()
        let stream = events.open(voice)
        stream.append("One.")
        await waitFor { events.starts == 1 }
        stream.append("Two.")
        await waitFor { factory.created.count == 2 }
        stream.fail()
        stream.finish()
        stream.append("Ignored.")
        for clip in factory.created { clip.finish() }
        XCTAssertTrue(factory.created.allSatisfy { $0.stopCount > 0 })
        XCTAssertTrue(player.appleTexts.isEmpty)
        XCTAssertEqual(factory.playOrder, [0])
        XCTAssertEqual(events.terminals, [.incomplete])
    }

    func testCloudClipFailureCannotReplayPartiallyHeardSentence() async throws {
        let player = Cloud.ChunkSpeechPlayerFake()
        let factory = Cloud.FakeChunkPlayerFactory()
        let voice = ReplyVoice(
            fetcher: Cloud.RecordingChunkFetcher(), player: player, snapshot: cloudSnapshot(),
            outcomeLog: makeThrowawayOutcomeLog(), chunkPlayers: factory
        )
        let events = Events()
        let stream = events.open(voice)
        stream.append("Partly heard.")
        await waitFor { events.starts == 1 }
        stream.append("Already prepared.")
        await waitFor { factory.created.count == 2 }
        try XCTUnwrap(factory.created.first).finish(success: false)
        stream.append("Too late.")
        stream.finish()
        XCTAssertEqual(factory.playOrder, [0])
        XCTAssertTrue(player.appleTexts.isEmpty)
        XCTAssertEqual(events.terminals, [.incomplete])
    }

    func testListeningPartwayThroughAChatFollowsTheSavedBubbleAndNeverReplaysTheDraft() async {
        let player = Cloud.ChunkSpeechPlayerFake()
        let voice = ReplyVoice(player: player, snapshot: Apple.PickSnapshot(), outcomeLog: makeThrowawayOutcomeLog())
        let speaker = ThreadSpeaker(engine: voice)
        let turn = ConverseTurnHandle(userMessageID: UUID(), startedAt: .now)
        turn.appendReplyDelta("The sky is **blue**. The ")
        XCTAssertNil(speaker.speakingMessageID)
        turn.toggleSpeech(using: speaker)
        await waitFor { player.appleTexts.count == 1 }
        XCTAssertEqual(player.appleTexts, ["The sky is blue."])
        XCTAssertEqual(speaker.speakingMessageID, turn.replyMessageID)
        turn.appendReplyDelta("grass is ")
        turn.finishSpeech("The sky is **blue**. The grass is green.")
        turn.clearReplyDraft()
        turn.appendReplyDelta("Stale tail.")
        XCTAssertEqual(player.appleTexts, ["The sky is blue.", "The grass is green."])
        XCTAssertEqual(speaker.state, .idle)
    }

    func testTwoWindowsShareLiveSpeechControlsAcrossPlayAndStop() async throws {
        let registry = InFlightTurnRegistry()
        let conversation = UUID()
        let turn = ConverseTurnHandle(userMessageID: UUID(), startedAt: .now)
        registry.noteBegan(conversation, lane: .viewModel, isCancellable: true, turn: turn)
        let otherView = try XCTUnwrap(registry.activeTurn(conversation))
        func makeSpeaker() -> ThreadSpeaker {
            ThreadSpeaker(engine: ReplyVoice(
                player: Cloud.ChunkSpeechPlayerFake(), snapshot: Apple.PickSnapshot(),
                outcomeLog: makeThrowawayOutcomeLog()))
        }
        let first = makeSpeaker()
        let second = makeSpeaker()
        turn.appendReplyDelta("The sky")

        let started = expectation(description: "The other window observes Listen")
        withObservationTracking {
            _ = otherView.isListening
        } onChange: {
            started.fulfill()
        }
        turn.toggleSpeech(using: first)
        await fulfillment(of: [started], timeout: 1)
        XCTAssertTrue(otherView.isListening)
        XCTAssertEqual(first.speakingMessageID, turn.replyMessageID)
        XCTAssertNil(second.speakingMessageID)
        otherView.toggleSpeech(using: second)
        XCTAssertFalse(turn.isListening)
        XCTAssertEqual(first.state, .idle)
        XCTAssertEqual(second.state, .idle)

        otherView.toggleSpeech(using: second)
        XCTAssertTrue(turn.isListening)
        XCTAssertEqual(second.speakingMessageID, turn.replyMessageID)
        let stopped = expectation(description: "Both windows notice when the owning speaker stops")
        withObservationTracking {
            _ = turn.isListening
        } onChange: {
            stopped.fulfill()
        }
        second.stop()
        await fulfillment(of: [stopped], timeout: 1)
        XCTAssertFalse(turn.isListening)
        XCTAssertEqual(turn.replyDraft, "The sky")
    }

    func testStopBeforeFirstSentenceCancelsAChatListen() {
        let player = Cloud.ChunkSpeechPlayerFake()
        let voice = ReplyVoice(player: player, snapshot: Apple.PickSnapshot(), outcomeLog: makeThrowawayOutcomeLog())
        let speaker = ThreadSpeaker(engine: voice)
        let turn = ConverseTurnHandle(userMessageID: UUID(), startedAt: .now)
        turn.appendReplyDelta("The sky")
        turn.toggleSpeech(using: speaker)
        XCTAssertEqual(speaker.state, .loading)
        _ = turn.requestStop()
        turn.appendReplyDelta(" is blue. The grass is green.")
        turn.finishSpeech("The sky is blue. The grass is green.")
        XCTAssertEqual(speaker.state, .idle)
        XCTAssertTrue(player.appleTexts.isEmpty)
    }

    func testPreflightStopAndLateHandlesCannotStealNewPlayback() throws {
        let player = Cloud.ChunkSpeechPlayerFake()
        let voice = ReplyVoice(player: player, snapshot: Apple.PickSnapshot(), outcomeLog: makeThrowawayOutcomeLog())
        let speaker = ThreadSpeaker(engine: voice)
        let first = try XCTUnwrap(speaker.beginStream(messageID: UUID()))
        XCTAssertEqual(speaker.state, .loading)
        speaker.stop()
        let id = UUID()
        let second = try XCTUnwrap(speaker.beginStream(messageID: id))
        first.append("Old.")
        first.cancel()
        first.fail()
        XCTAssertEqual(speaker.speakingMessageID, id)
        XCTAssertFalse(first.isActive)
        XCTAssertTrue(player.appleTexts.isEmpty)
        second.cancel()
        XCTAssertEqual(speaker.state, .idle)
    }

    func testMicCaptureBlocksNewListenAndCancelsPendingListen() throws {
        final class Mic: RecordingExclusivityAuthority {
            var isActivelyRecording = true
        }
        let mic = Mic()
        SpeechExclusivity.shared.register(recordingAuthority: mic)
        let voice = ReplyVoice(
            player: Cloud.ChunkSpeechPlayerFake(), snapshot: Apple.PickSnapshot(), outcomeLog: makeThrowawayOutcomeLog()
        )
        let speaker = ThreadSpeaker(engine: voice)
        XCTAssertNil(speaker.beginStream(messageID: UUID()))
        mic.isActivelyRecording = false
        let stream = try XCTUnwrap(speaker.beginStream(messageID: UUID()))
        mic.isActivelyRecording = true
        withExtendedLifetime(mic) { stream.append("First sentence.") }
        XCTAssertFalse(stream.isActive)
        XCTAssertEqual(speaker.state, .idle)
        XCTAssertEqual(speaker.finishedPlaybackCount, 0)
    }

    func testControlsKeepTheSameBubbleAndFallbackMarkerUntilValidation() async throws {
        let snapshot = cloudSnapshot()
        snapshot.apiKey = nil
        let voice = ReplyVoice(
            player: Cloud.ChunkSpeechPlayerFake(), snapshot: snapshot, outcomeLog: makeThrowawayOutcomeLog()
        )
        let speaker = ThreadSpeaker(engine: voice)
        let id = UUID()
        let stream = try XCTUnwrap(speaker.beginStream(messageID: id))
        stream.append("A first sentence.")
        await waitFor { speaker.state == .playing }
        XCTAssertEqual(speaker.speakState(for: id), .playing)
        XCTAssertTrue(speaker.usedFallbackVoice(for: id))
        stream.finish()
        XCTAssertEqual(speaker.state, .idle)
        XCTAssertEqual(speaker.finishedPlaybackCount, 1)
        XCTAssertTrue(speaker.usedFallbackVoice(for: id))
    }

    #if os(iOS)
    func testSystemInterruptionStopsLateSpeechAndDoesNotRestart() async throws {
        let player = Cloud.ChunkSpeechPlayerFake()
        let voice = ReplyVoice(player: player, snapshot: Apple.PickSnapshot(), outcomeLog: makeThrowawayOutcomeLog())
        let speaker = ThreadSpeaker(engine: voice)
        let stream = try XCTUnwrap(speaker.beginStream(messageID: UUID()))
        stream.append("Now.")
        await waitFor { speaker.state == .playing }
        speaker.handleAudioInterruption(.began)
        stream.append("Never.")
        speaker.handleAudioInterruption(.ended)
        stream.finish()
        XCTAssertEqual(player.appleTexts, ["Now."])
        XCTAssertEqual(speaker.state, .idle)
        XCTAssertFalse(stream.isActive)
    }
    #endif
}
