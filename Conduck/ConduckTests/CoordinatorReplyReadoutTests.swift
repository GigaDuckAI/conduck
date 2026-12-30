// SPDX-License-Identifier: Apache-2.0

// A completed short reply is read only while the matching invocation is
// alive. The same notification must still work when opening the app later.
// No sound, credentials, background task or real notification is generated.

#if os(iOS)
import XCTest
@testable import Conduck

@MainActor
final class CoordinatorReplyReadoutTests: XCTestCase {
    private let defaults = InMemoryDefaultsStore()
    private let conversation = UUID()
    private let answer = "Disk usage is 81 percent."
    private let apple = TTSSnapshot(providerID: "apple-tts", apiKey: nil, keyState: .notRequired,
                                    voice: nil, customModel: nil, customConfig: nil)

    func testFastReplyReadsTheExactPersistedIDAndColdNotificationTapDoesNotRepeat() async {
        let reader = CoordinatorReplyReadout(defaults: defaults)
        let request = reader.begin()
        let other = UUID()
        reader.landed(replyID: other, conversationID: conversation)
        reader.landed(replyID: request.replyID, conversationID: conversation)
        reader.landed(replyID: request.replyID, conversationID: conversation)
        var plays = 0
        let result = await reader.read(request, conversationID: conversation, approved: apple, voice: { self.apple },
                                      load: { replyID, task in
            XCTAssertEqual(replyID, request.replyID)
            XCTAssertEqual(task, self.conversation)
            return self.answer
        }, speak: { text, _, timeout in
            plays += 1
            XCTAssertEqual(text, self.answer)
            XCTAssertLessThanOrEqual(timeout, .seconds(14))
            XCTAssertTrue(reader.openedNotification(replyID: request.replyID))
            return .apple
        })
        XCTAssertEqual(result, .apple)
        XCTAssertEqual(plays, 1)
        reader.end(request)
        let cold = CoordinatorReplyReadout(defaults: InMemoryDefaultsStore(seed: defaults.dictionaryRepresentation()))
        XCTAssertTrue(cold.openedNotification(replyID: request.replyID))
        XCTAssertFalse(cold.openedNotification(replyID: other))
        XCTAssertFalse(cold.openedNotification(replyID: nil))
        XCTAssertFalse(defaults.dictionaryRepresentation().description.contains(answer))
    }

    func testLongCodeMissingOrUnrelatedReplyStaysInTheChat() async {
        let reader = CoordinatorReplyReadout(defaults: defaults)
        for text in [nil, "   ", "~~~swift\nlet value = 2\n~~~", String(repeating: "A", count: 600)] {
            let request = reader.begin()
            reader.landed(replyID: request.replyID, conversationID: conversation)
            let result = await reader.read(request, conversationID: conversation, approved: apple,
                                          voice: { self.apple }, load: { _, _ in text },
                                          speak: { _, _, _ in XCTFail("Unexpected speech"); return .silent })
            XCTAssertNil(result)
            XCTAssertFalse(reader.openedNotification(replyID: request.replyID))
        }
        let wrong = reader.begin()
        reader.landed(replyID: wrong.replyID, conversationID: UUID())
        let result = await reader.read(wrong, conversationID: conversation, approved: apple,
                                      voice: { self.apple }, load: { _, _ in XCTFail("Unexpected read"); return nil })
        XCTAssertNil(result)
    }

    func testChangedVoiceOrRevokedPermissionBlocksBeforeDisclosure() async {
        func endpoint(_ domain: String) -> TTSSnapshot {
            TTSSnapshot(providerID: "custom-openai-tts", apiKey: nil, keyState: .notRequired,
                        voice: nil, customModel: nil, customConfig: CustomTTSConfig(
                            url: URL(string: "https://\(domain).example.invalid/v1/audio/speech"),
                            model: "sample", auth: .none, certFingerprint: nil
                        ))
        }
        let reader = CoordinatorReplyReadout(defaults: defaults)
        for current in [nil, apple, endpoint("other")] {
            let request = reader.begin()
            reader.landed(replyID: request.replyID, conversationID: conversation)
            let result = await reader.read(request, conversationID: conversation, approved: endpoint("first"),
                                          voice: { current }, load: { _, _ in self.answer },
                                          speak: { _, _, _ in XCTFail("Unexpected speech"); return .silent })
            XCTAssertNil(result)
        }
    }

    func testNotificationTapOrNewRequestWhileLookingUpTheAnswerWins() async {
        let reader = CoordinatorReplyReadout(defaults: defaults)
        for tap in [false, true] {
            let request = reader.begin()
            reader.landed(replyID: request.replyID, conversationID: conversation)
            let result = await reader.read(request, conversationID: conversation, approved: apple,
                                          voice: { self.apple }, load: { _, _ in
                if tap {
                    XCTAssertFalse(reader.openedNotification(replyID: request.replyID))
                } else {
                    _ = reader.begin()
                }
                return self.answer
            }, speak: { _, _, _ in XCTFail("A superseded action spoke"); return .silent })
            XCTAssertNil(result)
            reader.end(request)
        }
    }

    func testTimeoutAndVoiceFailureKeepOrdinaryNotificationPlaybackAvailable() async {
        let reader = CoordinatorReplyReadout(defaults: defaults, waitLimit: .milliseconds(5))
        let pending = reader.begin()
        let late = await reader.read(pending, conversationID: conversation, approved: apple,
                                    voice: { self.apple }, load: { _, _ in XCTFail("No receipt"); return nil })
        XCTAssertNil(late)
        reader.landed(replyID: pending.replyID, conversationID: conversation)
        XCTAssertFalse(reader.openedNotification(replyID: pending.replyID))
        let fresh = CoordinatorReplyReadout(defaults: defaults)
        let next = fresh.begin()
        fresh.landed(replyID: next.replyID, conversationID: conversation)
        let silent = await fresh.read(next, conversationID: conversation, approved: apple,
                                      voice: { self.apple }, load: { _, _ in self.answer },
                                      speak: { _, _, _ in .silent })
        XCTAssertEqual(silent, .silent)
        XCTAssertFalse(fresh.openedNotification(replyID: next.replyID))
    }
}
#endif
