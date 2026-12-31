// SPDX-License-Identifier: Apache-2.0

// Conduck — watchOS deferred-relay queue: retryable vs terminal.
//
// The queue's claim IS its destructor: `claimEntry` removes the entry, cancels
// the outstanding transfer and DELETES the queue-owned audio. So the single
// most consequential question a failed delivery attempt asks is whether the
// verdict is terminal — and the answer decides whether words the user already
// spoke into their wrist survive (I6).
//
// The defect these tests lock out: `drain()` and `reconcile()` recognised ONE
// leave-queued case (`.sttProviderUnreachable`) and claimed on everything else,
// so a retryable `.sttKeyUnreadable` — an iPhone Keychain that has not been
// unlocked since a reboot — destroyed the capture at the very next drain
// trigger, seconds after the wrist had promised the transcript would arrive.
// The question is now the taxonomy's own (`AppError.isRetryable`), asked
// through `AppleRelayPendingQueue.leavesEntryQueued(after:)`.
//
// Two halves, because either alone would pass over the defect: the predicate is
// exercised directly, and a source guard proves both call sites actually route
// through it rather than keeping a hand-rolled `if case` beside it.
import XCTest
@testable import ConduckWatch_Watch_App

@MainActor
final class WatchRelayQueueRetryabilityTests: XCTestCase {

    // MARK: - 1. The classification

    /// The regression itself. 75 is retryable precisely because the identical
    /// bytes succeed the moment the phone is unlocked, so the entry must live.
    func testABlackoutLeavesTheQueueEntryAlive() {
        XCTAssertTrue(
            AppleRelayPendingQueue.leavesEntryQueued(after: AppError.sttKeyUnreadable),
            "A Keychain blackout claimed the queue entry, which deletes the audio the user spoke on their wrist. Nothing about the capture is wrong — one unlock makes the same bytes transcribe (I6)."
        )
    }

    /// NEGATIVE CONTROL for the assertion above: a predicate that answered true
    /// unconditionally would satisfy it while destroying the queue's entire
    /// terminal path (an entry that never claims re-fires until it ages out, and
    /// the user is never told why).
    func testATerminalVerdictStillClaimsTheEntry() {
        let terminal: [AppError] = [
            // 23 — the slot is PROVABLY empty. Re-firing reaches the same
            // answer until the user adds a key on their iPhone.
            .sttMissingAPIKey,
            // The queue's own headline payload: a model the iPhone doesn't have.
            .appleSpeechModelNotInstalled,
            // Audio the provider cannot process — a second attempt cannot fix
            // the bytes.
            .audioProcessingFailed,
        ]
        for error in terminal {
            XCTAssertFalse(
                AppleRelayPendingQueue.leavesEntryQueued(after: error),
                "\(error) kept its queue entry. A verdict that returns the same answer on every re-fire must claim, notify, and let the user move on."
            )
        }
    }

    /// The classification may not drift into a hand-maintained list of cases:
    /// that is exactly the shape that missed 75. It has to BE `isRetryable`.
    func testTheClassificationIsTheTaxonomysOwn() {
        let cases: [AppError] = [
            .sttKeyUnreadable,
            // The one case the old shape did recognise — pinned so this fix
            // cannot regress the behaviour it started from.
            .sttProviderUnreachable,
            .sttServerError,
            .sttTooManyRequests,
            .sttMissingAPIKey,
            .sttAuthFailed,
            .appleSpeechModelNotInstalled,
            .appleSpeechLanguageUnsupported,
            .audioProcessingFailed,
            .audioInvalid,
            .noSpeechDetected,
            .sttDecodingFailure,
        ]
        for error in cases {
            XCTAssertEqual(
                AppleRelayPendingQueue.leavesEntryQueued(after: error), error.isRetryable,
                "\(error) is classified differently by the queue than by `AppError.isRetryable`. The queue is not entitled to its own opinion about which verdicts clear on their own — every other retry affordance in the app reads that property."
            )
        }
    }

    /// A throw the taxonomy has never seen is terminal: leaving it queued would
    /// re-fire a verdict nothing can reason about until the age cap.
    func testAnUnrecognisedThrowIsTerminal() {
        struct Boom: Error {}
        XCTAssertFalse(AppleRelayPendingQueue.leavesEntryQueued(after: Boom()))
    }

    // MARK: - Queue retention and delivery

    private func entry(
        ageSeconds: TimeInterval = 0,
        id: String = UUID().uuidString
    ) -> AppleRelayPendingQueue.Entry {
        AppleRelayPendingQueue.Entry(
            audioFilePath: "/dev/null/\(id).m4a",
            language: nil,
            enqueuedAt: Date().timeIntervalSince1970 - ageSeconds,
            providerID: nil,
            conversationID: nil,
            requestID: id,
            lastAttemptAt: nil
        )
    }

    func testReadingAMixedQueueExcludesPrivateAndUnknownClipsBeforeDelivery() throws {
        let persisted = Data("""
        [
          {"audioFilePath":"/tmp/private.m4a","enqueuedAt":1,"requestID":"private","destination":"work"},
          {"audioFilePath":"/tmp/chat.m4a","enqueuedAt":2,"requestID":"chat"},
          {"audioFilePath":"/tmp/new.m4a","enqueuedAt":3,"requestID":"future","destination":"unknown"}
        ]
        """.utf8)
        let chats = AppleRelayPendingQueue.chatEntries(from: persisted)
        XCTAssertEqual(chats.map(\.requestID), ["chat"])
        let encoded = try JSONEncoder().encode(chats)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("destination"))
    }

    func testPrivateReceiptWithTranscriptNeverBecomesAChatReply() {
        let reply = AppleSpeechRelayCoordinator.replyOutcome(["result.text": "message", "result.work": true])
        guard case .failure = reply else { return XCTFail("Private receipt accepted as chat") }
        let chat = AppleSpeechRelayCoordinator.replyOutcome(["result.text": "message"])
        guard case .success("message") = chat else { return XCTFail("Ordinary transcript rejected") }
    }

    func testTheCapsStillEvictChatEntries() {
        let now = Date().timeIntervalSince1970
        let overflowing = (0...AppleRelayPendingQueue.maxEntryCount).map {
            entry(ageSeconds: TimeInterval($0))
        }
        let result = AppleRelayPendingQueue.applyCaps(to: overflowing, now: now)
        XCTAssertEqual(result.kept.count, AppleRelayPendingQueue.maxEntryCount)
        XCTAssertEqual(result.evicted.count, 1)
        XCTAssertEqual(
            result.evicted.first?.requestID, overflowing.first?.requestID,
            "Count eviction dropped something other than the OLDEST chat entry."
        )
        XCTAssertTrue(
            AppleRelayPendingQueue.applyCaps(
                to: [entry(ageSeconds: AppleRelayPendingQueue.maxEntryAge * 2)],
                now: now
            ).kept.isEmpty
        )
    }

    // MARK: - Live relay and deferred delivery

    private func makeRelayAudio() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-retention-\(UUID().uuidString).m4a")
        try Data(repeating: 0xCD, count: 4096).write(to: url)
        return url
    }

    /// The entry holding the pick is only half the guarantee: the queue has to
    /// HAND IT OVER. That half has no pure helper behind it — the defect is a
    /// dropped argument at one call site — so this drives the settlement with
    /// the dispatch substituted and reads what the queue actually passed.
    /// Deleting either binding from `completeEntry` fails here and nowhere else.
    ///
    /// The two shapes run separately because the entry itself keeps them
    /// exclusive: a pinned entry already names its conversation, and that
    /// conversation names its own gateway, so `enqueue` drops the ref for one.
    func testTheSettlementHandsTheDeferredHopWhicheverBindingTheEntryCarries() async throws {
        final class Handover: @unchecked Sendable {
            var calls = 0
            var transcript: String?
            var conversationID: UUID?
            var backendRef: String?
        }

        let pinned = UUID()
        let picked = RemoteAgentRef.custom(UUID()).rawString
        let shapes: [(name: String, pin: UUID?, ref: String?)] = [
            (name: "a pinned in-thread capture", pin: pinned, ref: nil),
            (name: "an Ask chooser pick", pin: nil, ref: picked)
        ]

        for shape in shapes {
            let handover = Handover()
            AppleRelayPendingQueue.deferredChatDispatch = { transcript, conversationID, backendRef in
                handover.calls += 1
                handover.transcript = transcript
                handover.conversationID = conversationID
                handover.backendRef = backendRef
            }
            defer {
                AppleRelayPendingQueue.deferredChatDispatch = AppleRelayPendingQueue.liveDeferredChatDispatch
            }

            let requestID = "handover-\(UUID().uuidString)"
            let audioURL = try makeRelayAudio()
            defer { try? FileManager.default.removeItem(at: audioURL) }
            _ = AppleRelayPendingQueue.shared.enqueue(
                requestID: requestID,
                audioFileURL: audioURL,
                language: nil,
                conversationID: shape.pin,
                backendRef: shape.ref
            )
            defer { _ = AppleRelayPendingQueue.shared.claimEntry(requestID: requestID) }

            await AppleRelayPendingQueue.shared.reconcile(
                requestID: requestID,
                outcome: .success("the words")
            )
            // A replay arriving after the first claim cannot dispatch twice.
            await AppleRelayPendingQueue.shared.reconcile(
                requestID: requestID,
                outcome: .success("duplicate")
            )

            XCTAssertEqual(handover.calls, 1,
                           "\(shape.name): the settled chat entry never reached the deferred dispatch at all.")
            XCTAssertEqual(handover.transcript, "the words")
            XCTAssertEqual(
                handover.conversationID, shape.pin,
                "\(shape.name): the entry's pin was dropped on the way to the hop — the deferred ask lands in a NEW thread instead of the one it was spoken into."
            )
            XCTAssertEqual(
                handover.backendRef, shape.ref,
                "\(shape.name): the entry's gateway was dropped on the way to the hop — the words go to whichever gateway happens to be default when the phone comes back."
            )
        }
    }

    /// The gateway the person picked has to reach the ENTRY, because the
    /// settlement has nowhere else to read it: the Ask hint is one-shot and
    /// belongs to the live hop, and a `.new` draft has no conversation to pin.
    func testADeferredChatEntryCarriesThePickedGateway() async throws {
        let picked = RemoteAgentRef.custom(UUID()).rawString
        defer { WatchSettingsReader.shared.clearPendingInAppNewConversationBackend() }

        let service = WatchRecordingService()
        service.store = ConversationStore(inMemory: true)
        var relayed: String?
        service.relayTranscribe = { requestID, _, _, _ in
            relayed = requestID
            throw AppError.sttProviderUnreachable
        }
        WatchSettingsReader.shared.setPendingInAppNewConversationBackend(picked)
        let audioURL = try makeRelayAudio()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        await service.runRelay(audioFileURL: audioURL, originalFileURL: audioURL, providerID: nil,
                               generation: service.captureGeneration)
        let requestID = try XCTUnwrap(relayed, "The relay seam was never reached.")
        defer { _ = AppleRelayPendingQueue.shared.claimEntry(requestID: requestID) }
        let entry = try XCTUnwrap(AppleRelayPendingQueue.shared.peekEntry(requestID: requestID))
        XCTAssertEqual(entry.backendRef, picked)
        XCTAssertEqual(
            WatchSettingsReader.shared.peekPendingInAppNewConversationBackend(), picked,
            "The enqueue consumed the hint the live hop still needs."
        )
    }

    /// The persisted half: `backendRef` is additive, so an entry without one
    /// must keep the exact shape it had before the field existed.
    func testAnEntryWithNoAddressedGatewayKeepsItsOldSerializedShape() throws {
        let plain = entry()
        let blob = try XCTUnwrap(String(data: try JSONEncoder().encode(plain), encoding: .utf8))
        XCTAssertFalse(
            blob.contains("backendRef"),
            "An entry that named no gateway now serializes a key for one. The absent value IS the answer."
        )

        let legacy = Data("""
        [{"audioFilePath":"/tmp/legacy.m4a","enqueuedAt":1,"requestID":"legacy-id"}]
        """.utf8)
        let old = try JSONDecoder().decode([AppleRelayPendingQueue.Entry].self, from: legacy)
        XCTAssertNil(old.first?.backendRef,
                     "A blob written before the field existed must decode as naming no gateway, not fail.")
    }

    /// A terminal verdict consumes the queued recording.
    func testAFailedChatRelayStillClaimsItsEntry() async throws {
        let service = WatchRecordingService()
        service.store = ConversationStore(inMemory: true)
        var relayed: String?
        service.relayTranscribe = { requestID, _, _, _ in
            relayed = requestID
            throw AppError.appleSpeechModelNotInstalled
        }

        let baseline = AppleRelayPendingQueue.shared.entryCount
        let audioURL = try makeRelayAudio()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        await service.runRelay(audioFileURL: audioURL, originalFileURL: audioURL, providerID: nil,
                               generation: service.captureGeneration)

        let requestID = try XCTUnwrap(relayed)
        XCTAssertNil(
            AppleRelayPendingQueue.shared.peekEntry(requestID: requestID),
            "A terminal chat verdict must still claim — an entry that never claims re-fires until it ages out and the user is never told why."
        )
        XCTAssertEqual(AppleRelayPendingQueue.shared.entryCount, baseline)
        guard case .error = service.state else {
            return XCTFail("Chat keeps its error state and its Retry affordance.")
        }
    }

    // MARK: - 2. The notification sentence

    /// The shared 75 copy says "this device". This body renders on the WRIST —
    /// where that phrase reads as the watch the user just recorded on, which is
    /// unlocked — and mirrors to the paired iPhone's lock screen, where it is
    /// ambiguous a second way. The Keychain that blacked out on a relayed
    /// capture is always the iPhone's, so the body names it.
    func testTheBlackoutNotificationBodyNamesTheDevice() throws {
        let body = AppleRelayPendingQueue.notificationBody(
            for: .sttKeyUnreadable,
            fallback: "fallback copy"
        )
        XCTAssertTrue(
            body.contains("iPhone"),
            "The blackout notification body no longer names the iPhone. On the wrist and on a lock screen, an unnamed device is the wrong device."
        )
        XCTAssertFalse(
            body.lowercased().contains("this device"),
            "The blackout notification body says \"this device\" — the exact phrase this arm exists to keep off the wrist."
        )
    }

    /// NEGATIVE CONTROL. The assertions above pass vacuously the day the shared
    /// copy stops saying "this device" — at which point the arm they guard is
    /// answering a hazard that no longer exists, and this test should be the one
    /// that says so.
    func testTheSharedBlackoutCopyIsStillTheHazard() throws {
        let shared = try XCTUnwrap(AppError.sttKeyUnreadable.errorDescription)
        XCTAssertTrue(
            shared.lowercased().contains("this device"),
            "`AppError.sttKeyUnreadable`'s shared copy no longer says \"this device\", so the device-naming arm in `notificationBody` guards nothing. Re-point this file at whatever phrase is ambiguous now, or retire the arm."
        )
        let body = AppleRelayPendingQueue.notificationBody(
            for: .sttKeyUnreadable,
            fallback: "fallback copy"
        )
        XCTAssertNotEqual(
            body, shared,
            "The notification body fell back to the shared copy, so the arm is gone."
        )
    }

    // MARK: - 3. Source guard on the two call sites
    //
    // The predicate being right proves nothing about `drain()` and
    // `reconcile()`, which is where the defect actually lived — and neither has
    // a runtime seam a test can reach: both need `WCSession` activation, the
    // singleton's disk-touching `init` and a paired iPhone. So the call sites
    // are checked against the source, with the OLD shape as the negative
    // control: `case .sttProviderUnreachable` was the single-case match that
    // sent every other retryable verdict into the claim-and-delete branch.

    /// `.../Conduck/Conduck` — the Xcode project container.
    private func projectContainerURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // .../ConduckWatchTests
            .deletingLastPathComponent()   // .../Conduck/Conduck
    }

    /// Drops `//`-to-end-of-line on every line, so prose describing the rule can
    /// never satisfy a check on whether the code performs it.
    private func strippingComments(_ source: String) -> String {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                guard let marker = line.range(of: "//") else { return line }
                return line[line.startIndex..<marker.lowerBound]
            }
            .joined(separator: "\n")
    }

    private func queueSource() throws -> String {
        let url = projectContainerURL()
            .appendingPathComponent("ConduckWatch Watch App/Services/AppleRelayPendingQueue.swift")
        guard let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw XCTSkip("Queue source unreadable at \(url.path) — this guard runs against a checkout only.")
        }
        return strippingComments(source)
    }

    func testBothDispatchPathsClassifyThroughThePredicate() throws {
        let code = try queueSource()
        XCTAssertEqual(
            code.components(separatedBy: "leavesEntryQueued(after:").count - 1, 2,
            "`drain()` and `reconcile()` must BOTH decide terminality through `leavesEntryQueued(after:)`. Exactly two call sites are expected; a third means a new path needs its own review, and fewer than two means one path is deciding on its own again."
        )
        XCTAssertFalse(
            code.contains("case .sttProviderUnreachable"),
            "A single-case `if case .sttProviderUnreachable` is back in the queue. That is the defect shape: it classifies exactly one retryable verdict as leave-queued and sends every other one — a Keychain blackout among them — into the branch that claims the entry and deletes the user's audio."
        )
    }
}
