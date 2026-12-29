// SPDX-License-Identifier: Apache-2.0

// The transport is a real foreground URLSession over a gated URLProtocol.
// Hold back the end of the stream until the fake speaker has received the
// first sentence. A buffered implementation or a replay cannot pass. All
// storage is in memory. No car, microphone, audible output or network.

#if os(iOS)
import AVFAudio
import XCTest
@testable import Conduck

@MainActor
final class CarPlayStreamingTests: XCTestCase {
    private nonisolated final class Gateway: URLProtocol {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var requests: [String: [Gateway]] = [:]

        static func requests(for key: String) -> [Gateway] {
            lock.withLock { requests[key] ?? [] }
        }

        static func forget(_ key: String) {
            lock.withLock { requests[key] = nil }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let key = request.url!.pathComponents[1]
            Self.lock.withLock { Self.requests[key, default: []].append(self) }
        }

        override func stopLoading() {}

        func headers(_ type: String = "text/event-stream", status: Int = 200) {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status,
                httpVersion: nil, headerFields: ["Content-Type": type])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }

        func write(_ text: String) {
            client?.urlProtocol(self, didLoad: Data(text.utf8))
        }

        func prefix() {
            headers()
            write("data: {\"choices\":[{\"delta\":{\"content\":\"The sky is blue. The \"}}]}\n\n")
        }

        func finish() {
            write("data: {\"choices\":[{\"delta\":{\"content\":\"grass is green.\"}}]}\n\n")
            write("data: [DONE]\n\n")
            // No EOF. The protocol is complete even on a kept-open socket.
        }

        func disconnect() {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        }

        func eof() {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    @MainActor
    private final class Speaker {
        var handle: ReplySpeechStream?
        var played: [String] = []
        var stops = 0
        var firstAudio: CarPlayReplyStream.FirstAudio?

        func begin(
            _ first: @escaping CarPlayReplyStream.FirstAudio,
            _ completion: @escaping CarPlayReplyStream.Completion
        ) -> ReplySpeechStream {
            firstAudio = first
            let stream = ReplySpeechStream(
                start: { _ in },
                stop: { [weak self] in self?.stops += 1 },
                completion: completion
            )
            stream.useApple { [weak self] text in self?.played.append(text) }
            handle = stream
            return stream
        }
    }

    @MainActor
    private final class Turn {
        let key = UUID().uuidString
        let token = CarPlayRecordingService.mintTurnToken()
        let store: ConversationStore
        let speaker = Speaker()

        init(store: ConversationStore = ConversationStore(inMemory: true)) {
            self.store = store
        }
        lazy var uploader = CarPlayConverseUploader(store: store, protocolClass: Gateway.self)
        lazy var service = CarPlayRecordingService(
            awaitingReplyForTesting: token, owner: uploader, startStream: speaker.begin)
        var requests: [Gateway] { Gateway.requests(for: key) }
        var id = UUID()

        func start(active: Bool = true) async throws -> Gateway {
            if active { uploader.setActiveService(service) }
            let conversation = try await store.createConversation(backend: "openrouter")
            id = conversation.id
            let user = try await store.appendMessage(
                role: "user", text: "Describe the scene.", conversationID: id,
                sourceDevice: "carplay", status: "sending")
            try await uploader.uploadConverse(
                backend: .openrouter, ref: .builtin(.openrouter),
                url: URL(string: "https://example.invalid/\(key)")!,
                token: "", authScheme: .none, model: nil, priorTurns: [],
                newUserText: user.text, conversationID: id, userMessageID: user.id,
                streamAttemptID: try XCTUnwrap(user.deliveryAttemptID),
                fileTransferLaneID: nil, outboxKey: nil, turnToken: token
            )
            try await wait { !self.requests.isEmpty }
            let gateway = try XCTUnwrap(requests.first)
            XCTAssertEqual(gateway.request.httpMethod, "POST")
            XCTAssertTrue(gateway.request.value(forHTTPHeaderField: "Accept")?.contains("text/event-stream") == true)
            return gateway
        }

        func wait(_ ready: () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while try await !ready() {
                if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func settle() async throws -> [MessageRecord] {
            try await wait {
                let messages = try await self.store.fetchMessages(for: self.id)
                return messages.first?.status != "sending"
            }
            XCTAssertEqual(requests.count, 1)
            return try await store.fetchMessages(for: id)
        }

        func close() {
            service.teardown()
            uploader.cancel(turnToken: token)
            Gateway.forget(key)
        }
    }

    func testTakingTheCarMicrophoneRetiresAPendingPhoneListen() throws {
        let speaker = ThreadSpeaker(engine: ReplyVoice(outcomeLog: makeThrowawayOutcomeLog()))
        let handle = try XCTUnwrap(speaker.beginStream(messageID: UUID()))
        let turn = Turn()
        defer { turn.close() }
        _ = turn.service
        XCTAssertFalse(handle.isActive)
        handle.append("Late speech.")
        XCTAssertNil(speaker.speakingMessageID)
        XCTAssertNil(speaker.beginStream(messageID: UUID()))
    }

    func testEarlySpeechBeforeDoneAndSavedTailWithoutReplay() async throws {
        let turn = Turn()
        defer { turn.close() }
        let gateway = try await turn.start()
        gateway.prefix()
        try await turn.wait { !turn.speaker.played.isEmpty }
        XCTAssertEqual(turn.speaker.played, ["The sky is blue."])
        let pending = try await turn.store.fetchMessages(for: turn.id)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.status, "sending")
        turn.speaker.handle?.playbackEnded(.finished)
        XCTAssertEqual(turn.speaker.stops, 0)
        XCTAssertEqual(turn.service.state, .processing)
        turn.speaker.firstAudio?()
        XCTAssertEqual(turn.service.state, .speaking)
        gateway.finish()
        let saved = try await turn.settle()
        XCTAssertEqual(saved.map(\.role), ["user", "agent"])
        XCTAssertEqual(saved.last?.text, "The sky is blue. The grass is green.")
        try await turn.wait { turn.speaker.played.count == 2 }
        turn.service.handleReplyDelta("Late text. Extra", turnToken: turn.token)
        turn.service.handleBackgroundReply("Replay.", conversationID: turn.id, turnToken: turn.token, replyStamp: .now)
        XCTAssertEqual(turn.speaker.played, ["The sky is blue.", "The grass is green."])
        XCTAssertEqual(turn.speaker.stops, 0)
        turn.speaker.handle?.playbackEnded(.finished)
        XCTAssertEqual(turn.speaker.stops, 1)
    }

    func testStopFrameWithoutDoneNeedsCleanCloseToSaveAndSpeakTail() async throws {
        for cleanClose in [true, false] {
            let turn = Turn()
            defer { turn.close() }
            let gateway = try await turn.start()
            gateway.headers()
            gateway.write(#"data: {"choices":[{"index":0,"delta":{"content":"Небо голубое. Трава зелёная."},"finish_reason":"stop"}]}"# + "\n\n")
            try await turn.wait { !turn.speaker.played.isEmpty }
            turn.speaker.firstAudio?()
            XCTAssertEqual(turn.speaker.played, ["Небо голубое."])
            let pending = try await turn.store.fetchMessages(for: turn.id)
            XCTAssertEqual(pending.map(\.role), ["user"])
            XCTAssertEqual(pending.first?.status, "sending")

            if cleanClose { gateway.eof() } else { gateway.disconnect() }
            let saved = try await turn.settle()
            if cleanClose {
                XCTAssertEqual(saved.map(\.role), ["user", "agent"])
                XCTAssertEqual(saved.last?.text, "Небо голубое. Трава зелёная.")
                turn.speaker.handle?.playbackEnded(.finished)
                try await turn.wait { turn.speaker.played.count == 2 }
                XCTAssertEqual(turn.speaker.played, ["Небо голубое.", "Трава зелёная."])
                turn.speaker.handle?.playbackEnded(.finished)
            } else {
                XCTAssertEqual(saved.map(\.role), ["user"])
                XCTAssertEqual(saved.first?.failureCode, AppError.remoteAgentStreamInterrupted.errorCode)
                try await turn.wait { !turn.service.sessionActive }
                XCTAssertEqual(turn.speaker.played, ["Небо голубое."])
            }
            XCTAssertEqual(turn.speaker.stops, 1)
        }
    }

    func testMapsSilencesTheVoiceButSavesTheOriginalRequest() async throws {
        let turn = Turn()
        defer { turn.close() }
        let gateway = try await turn.start()
        gateway.prefix()
        try await turn.wait { !turn.speaker.played.isEmpty }
        turn.service.setSceneActive(false)
        XCTAssertEqual(turn.speaker.stops, 1)
        XCTAssertFalse(turn.service.sessionActive)
        turn.service.setSceneActive(true)
        gateway.finish()
        let saved = try await turn.settle()
        XCTAssertEqual(saved.first?.status, "sent")
        XCTAssertEqual(saved.last?.text, "The sky is blue. The grass is green.")
        XCTAssertEqual(turn.speaker.played, ["The sky is blue."])
    }

    func testAReopenedSessionNeverCancelsOrSpeaksForThePreviousDrive() async throws {
        let old = Turn()
        let current = Turn(store: old.store)
        current.uploader = old.uploader
        defer { current.close(); old.close() }
        let older = try await old.start()
        old.service.voiceModalDisappeared()
        old.service.setSceneActive(false)
        // Both uploads have the same task number in their own sessions.
        let newer = try await current.start()
        older.prefix()
        newer.prefix()
        try await current.wait { !current.speaker.played.isEmpty }
        current.service.endFromButton()
        older.finish()
        let saved = try await old.settle()
        let cancelled = try await current.settle()
        XCTAssertEqual(saved.last?.text, "The sky is blue. The grass is green.")
        XCTAssertEqual(cancelled.count, 1)
        XCTAssertEqual(cancelled.first?.status, "failed")
        XCTAssertTrue(old.speaker.played.isEmpty)
        XCTAssertEqual(current.speaker.played, ["The sky is blue."])
    }

    func testEndStopsPlaybackAndCancelsOpenConnection() async throws {
        let turn = Turn()
        defer { turn.close() }
        let gateway = try await turn.start()
        gateway.prefix()
        try await turn.wait { !turn.speaker.played.isEmpty }
        turn.service.endFromButton()
        XCTAssertEqual(turn.speaker.stops, 1)
        XCTAssertFalse(turn.service.sessionActive)
        let saved = try await turn.settle()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.status, "failed")
    }

    func testAudioInterruptionStopsBothSynthesisAndPlaybackWithoutResuming() async throws {
        for phase in [CarPlayRecordingService.State.processing, .speaking] {
            let turn = Turn()
            defer { turn.close() }
            let gateway = try await turn.start()
            gateway.prefix()
            try await turn.wait { !turn.speaker.played.isEmpty }
            turn.service.state = phase
            turn.service.handleInterruption(.began)
            XCTAssertFalse(turn.service.sessionActive)
            XCTAssertEqual(turn.speaker.stops, 1)
            turn.service.handleInterruption(.ended)
            let saved = try await turn.settle()
            XCTAssertEqual(turn.service.state, .idle)
            XCTAssertEqual(saved.count, 1)
            XCTAssertEqual(saved.first?.status, "failed")
        }
    }

    func testDisconnectDuringPlaybackStopsSpeechWithoutSavingAPartialAnswer() async throws {
        let turn = Turn()
        defer { turn.close() }
        let gateway = try await turn.start()
        gateway.prefix()
        try await turn.wait { !turn.speaker.played.isEmpty }
        turn.speaker.firstAudio?()
        XCTAssertEqual(turn.service.state, .speaking)
        gateway.disconnect()
        let saved = try await turn.settle()
        try await turn.wait { !turn.service.sessionActive }
        XCTAssertEqual(turn.speaker.stops, 1)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.status, "failed")
        XCTAssertEqual(saved.first?.failureCode, AppError.remoteAgentStreamInterrupted.errorCode)
        XCTAssertEqual(turn.service.announcementForTesting, String(localized: "carplay.error.replyInterrupted.speak",
            defaultValue: "The reply was interrupted.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
        turn.speaker.firstAudio?()
        XCTAssertEqual(turn.service.state, .idle)
    }

    func testCompleteJSONAndExplicitRefusalEachUseOneRequest() async throws {
        for status in [200, 400] {
            let turn = Turn()
            defer { turn.close() }
            let gateway = try await turn.start(active: false)
            gateway.headers("application/json", status: status)
            gateway.write(status == 200
                ? #"{"choices":[{"message":{"content":"All at once."}}]}"#
                : #"{"error":{"code":"streaming_not_supported"}}"#)
            gateway.eof()
            let saved = try await turn.settle()
            if status == 200 {
                XCTAssertEqual(saved.last?.text, "All at once.")
                XCTAssertEqual(saved.count, 2)
            } else {
                XCTAssertEqual(saved.first?.failureCode, AppError.remoteAgentStreamingUnsupported.errorCode)
                XCTAssertEqual(saved.count, 1)
            }
        }
    }

    func testStaleCallbacksAndFailedSaveNeverRestartSpeech() {
        let turn = Turn()
        defer { turn.close() }
        let service = turn.service
        let text = "The sky is blue. The grass is green."
        service.handleReplyDelta(text, turnToken: turn.token &+ 1)
        XCTAssertTrue(turn.speaker.played.isEmpty)
        service.handleReplyDelta(text, turnToken: turn.token)
        XCTAssertEqual(turn.speaker.played, ["The sky is blue."])
        service.handleBackgroundReply(text, conversationID: turn.id, turnToken: turn.token, replyStamp: nil)
        XCTAssertFalse(service.sessionActive)
        XCTAssertEqual(turn.speaker.stops, 1)
        service.handleReplyDelta(text, turnToken: turn.token)
        XCTAssertEqual(turn.speaker.played, ["The sky is blue."])
    }

    func testVoiceFailureWaitsForPersistenceAndCannotReplayPrefix() {
        let voice = Speaker()
        let stream = CarPlayReplyStream(start: voice.begin, onFirstAudio: {})
        stream.append("The sky is blue. The")
        voice.handle?.playbackEnded(.incomplete)
        XCTAssertEqual(voice.stops, 1)
        stream.append(" grass is green. The trees are tall.")
        var results: [SpeakTerminal] = []
        XCTAssertTrue(stream.finish("The sky is blue. The grass is green. The trees are tall.") {
            results.append($0)
        })
        XCTAssertEqual(results, [.incomplete])
        XCTAssertEqual(voice.played, ["The sky is blue."])
    }
}
#endif
