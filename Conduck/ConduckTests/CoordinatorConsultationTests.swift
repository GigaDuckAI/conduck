// SPDX-License-Identifier: Apache-2.0

// Pair the real session, interactive message and eligibility checks. Only the
// decision lookup and final send are stubs. No URL, speech engine, paired
// device or live credential is involved.

import XCTest
@testable import Conduck

@MainActor
final class CoordinatorConsultationTests: XCTestCase {
    private let draft = "Tell the office server to check yesterday’s error logs."

    private func roster(secondName: String = "Cedar", secondRole: String = "Oslo servers",
                        key: String = "fixture-service", automatic: Bool = false) -> CoordinatorRoster {
        func candidate(_ backend: RemoteAgentBackend, name: String, notes: String) -> CoordinatorCandidate {
            let snapshot = SettingsManager.RemoteAgentSnapshot(
                backend: backend, ref: .builtin(backend), url: URL(string: "https://example.invalid")!,
                token: "fixture-server", authScheme: .bearer, model: "fixture-model",
                certFingerprintHex: nil, activeSessionID: nil
            )
            let profile = CoordinatorProfile(included: true, capabilities: [.code], notes: notes, voiceAlias: name)
            return CoordinatorCandidate(snapshot: snapshot, name: "Display \(backend.rawValue)", profile: profile)
        }
        return CoordinatorRoster(enabled: true, token: key, candidates: [
            candidate(.openclaw, name: "Beacon", notes: "Boston servers"),
            candidate(.hermes, name: secondName, notes: secondRole)
        ], automatic: automatic)
    }

    func testReopenedDraftCrossesPairedLinkForAdviceButOnlyOriginalDeviceSends() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = roster()
        var lookupCount = 0
        var sendCount = 0
        var pairedQueries: [CoordinatorVoiceQuery] = []
        func consult(_ query: CoordinatorVoiceQuery) async throws -> CoordinatorVoiceAdvice {
            let packet = CoordinatorVoiceWire(id: UUID(), query: query)
            let message = try packet.message()
            XCTAssertTrue(PropertyListSerialization.propertyList(message, isValidFor: .binary))
            let received = try XCTUnwrap(CoordinatorVoiceWire.decode(message))
            pairedQueries.append(received.query)
            let advice = try await CoordinatorConsultation.resolve(
                received.query, load: { configuration }, speak: { true }
            ) { text, hint, roster, context in
                lookupCount += 1
                XCTAssertEqual(text, self.draft)
                XCTAssertEqual(hint, lookupCount == 1 ? nil : "The one in Oslo.")
                XCTAssertEqual(context, .empty)
                let roles = roster.eligible.compactMap(\.role)
                XCTAssertFalse(roles.joined().contains("Cedar"))
                XCTAssertFalse(roles.joined().contains("Beacon"))
                return hint == nil ? nil : CoordinatorRoute(gatewayIndex: 1, task: nil, canSendAutomatically: false)
            }
            let reply = received.reply(.success(advice))
            let contents = String(decoding: try XCTUnwrap(reply["payload"] as? Data), as: UTF8.self)
            for forbidden in ["fixture-service", "fixture-server", "fixture-model", "example.invalid",
                              "servers", "Display", "error logs"] {
                XCTAssertFalse(contents.contains(forbidden))
            }
            let decoded = try packet.receive(reply)
            XCTAssertTrue(decoded.speak)
            return decoded
        }
        func run(_ words: String) async -> CoordinatorVoiceResult {
            let session = CoordinatorVoiceSession(store: .init(directory: directory), language: { .english })
            return await session.run(words, consult: { input in
                try await consult(input.map { .draft($0) } ?? .roster)
            }, clarify: { original, clue, previous in
                try await consult(.clue(original: original, hint: clue, stamp: previous))
            }, send: { original, recipient, task, automatic in
                sendCount += 1
                XCTAssertNil(task)
                XCTAssertFalse(automatic)
                XCTAssertEqual(original, self.draft)
                XCTAssertTrue(recipient.matches(configuration.eligible[1].snapshot))
                return UUID()
            })
        }
        let first = await run(draft)
        XCTAssertEqual(first, .ask(["Beacon", "Cedar"]))
        let hint = await run("The one in Oslo.")
        XCTAssertEqual(hint, .confirm("Cedar"))
        XCTAssertEqual(sendCount, 0)
        let final = await run("Send to Cedar.")
        let duplicate = await run("Send to Cedar")
        XCTAssertEqual(final, .sent("Cedar"))
        XCTAssertEqual(duplicate, .noPending)
        XCTAssertEqual(lookupCount, 2)
        XCTAssertEqual(sendCount, 1)
        XCTAssertEqual(pairedQueries.count, 4)
        XCTAssertEqual(pairedQueries.last, .roster)
    }

    func testChangedKeyOrRoleStopsOldDraftBeforeAnyNewLookup() async throws {
        let original = roster()
        let advice = try await CoordinatorConsultation.resolve(.roster, load: { original }, speak: { false }) {
            _, _, _, _ in XCTFail("Roster refresh must not run a decision"); return nil
        }
        for replacement in [roster(secondRole: "Oslo filing cabinets"), roster(key: "replacement"), roster(automatic: true)] {
            do {
                _ = try await CoordinatorConsultation.resolve(.clue(original: draft, hint: "Boston", stamp: advice.stamp),
                                                             load: { replacement }, speak: { false }) { _, _, _, _ in
                    XCTFail("Draft must not reach a different decision account or roster")
                    return nil
                }
                XCTFail("Replaced roster accepted")
            } catch { XCTAssertEqual(error as? CoordinatorVoiceProblem, .changed) }
        }
    }

    func testWatchDisableAndUnusableAliasesRefuseBeforeLookupAndAtReturn() async throws {
        for (name, enabled, expected) in [("Beacon cancel", true, CoordinatorVoiceProblem.names),
                                          ("Ask.example.org", true, .names), ("Cedar", false, .setup)] {
            let input = roster(secondName: name)
            do {
                _ = try await CoordinatorConsultation.resolve(.draft(draft), permitted: { enabled },
                                                             load: { input }, speak: { false }) { _, _, _, _ in
                    XCTFail("Preflight failed to protect the draft"); return nil
                }
                XCTFail("Invalid gate accepted")
            } catch { XCTAssertEqual(error as? CoordinatorVoiceProblem, expected) }
        }
        var permitted = true
        do {
            _ = try await CoordinatorConsultation.resolve(.draft(draft), permitted: { permitted },
                                                         load: { self.roster() }, speak: { true }) { _, _, _, _ in
                permitted = false
                return nil
            }
            XCTFail("Disabled watch received an answer")
        } catch { XCTAssertEqual(error as? CoordinatorVoiceProblem, .setup) }
    }

    func testStaleOrMalformattedReplyCannotEnableVoiceOrPickARecipient() async throws {
        let request = CoordinatorVoiceWire(id: UUID(), query: .roster)
        let other = CoordinatorVoiceWire(id: UUID(), query: .roster)
        let late = CoordinatorVoiceWire(id: UUID(), query: .draft(draft), created: Date(timeIntervalSinceNow: -12))
        XCTAssertNil(CoordinatorVoiceWire.decode(try late.message()))
        XCTAssertFalse(request.isCurrent(at: request.created.addingTimeInterval(CoordinatorVoiceWire.responseWindow)))
        XCTAssertFalse(request.isCurrent(at: request.created.addingTimeInterval(-60)))
        let options = roster().eligible.compactMap(CoordinatorVoiceOption.init(candidate:))
        let advice = CoordinatorVoiceAdvice(options: options, stamp: Data(repeating: 3, count: 32), suggestion: nil)
        XCTAssertThrowsError(try request.receive(other.reply(.success(advice))))
        XCTAssertThrowsError(try request.receive(request.reply(.success(
            .init(options: options, stamp: advice.stamp, suggestion: 1)
        ))))
        XCTAssertThrowsError(try request.receive(request.reply(.success(
            .init(options: [options[0], options[0]], stamp: advice.stamp, suggestion: nil)
        ))))
        XCTAssertThrowsError(try CoordinatorVoiceWire(id: UUID(), query: .draft("  ")).message())
        XCTAssertNil(CoordinatorVoiceWire.decode(["kind": CoordinatorVoiceWire.kind, "payload": Data(count: 48_001)]))
    }

    func testNaturalHintRequiresTheStricterDecisionPolicy() throws {
        let reply = Data(#"{"answers":{"route":{"type":"choice","choice":"A","probabilities":{"A":0.92,"B":0.08,"C":0}}}}"#.utf8)
        XCTAssertEqual(try CoordinatorClient.selection(from: reply, roleCount: 2), 0)
        XCTAssertNil(try CoordinatorClient.selection(from: reply, roleCount: 2, clarifying: true))
        let request = try CoordinatorClient.request(text: draft, roles: ["Oslo", "Boston"], token: "fixture", clarification: "The one in Oslo")
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["state"] as? String, "Original request: \(draft)\nGateway clarification: The one in Oslo")
        XCTAssertThrowsError(try CoordinatorClient.request(text: draft, roles: ["Oslo", "Boston"],
                                                          token: "fixture", clarification: " "))
    }

    func testPairedDecisionBindsTheExactOriginatingTaskAndRespectsReviewPreference() async throws {
        let recipient = try XCTUnwrap(CoordinatorVoiceOption(candidate: roster().eligible[0]))
        let conversation = UUID()
        let seal = CoordinatorTasks.seal(id: conversation, destination: recipient.destination)
        let task = CoordinatorTaskRef(conversationID: conversation, tailID: UUID(), seal: seal)
        let context = CoordinatorTaskContext(tasks: [
            .init(ref: task, backend: "openclaw", opening: draft, active: true)
        ])
        let packet = CoordinatorVoiceWire(id: UUID(), query: .draft("And yesterday?", context: context))
        let query = try XCTUnwrap(CoordinatorVoiceWire.decode(packet.message())).query
        for automatic in [false, true] {
            let config = roster(automatic: automatic)
            let advice = try await CoordinatorConsultation.resolve(query, load: { config }, speak: { false }) {
                text, clue, _, fromWatch in
                XCTAssertEqual(text, "And yesterday?")
                XCTAssertNil(clue)
                XCTAssertEqual(fromWatch, context)
                // The caller must enforce the selected preference even if
                // the routing policy says the prediction is confident.
                return .init(gatewayIndex: 0, task: task, canSendAutomatically: true)
            }
            let response = packet.reply(.success(advice))
            let result = try packet.receive(response)
            XCTAssertEqual(result.task, task)
            XCTAssertEqual(result.automatic, automatic)
            XCTAssertEqual(result.suggestion, 0)
            XCTAssertFalse(String(decoding: try XCTUnwrap(response["payload"] as? Data), as: UTF8.self).contains(draft))
        }
    }

    func testPairedLinkRejectsTaskInjectionOrAutomaticPermissionOnAClue() throws {
        let options = roster().eligible.compactMap(CoordinatorVoiceOption.init(candidate:))
        let conversation = UUID()
        let seal = CoordinatorTasks.seal(id: conversation, destination: options[0].destination)
        let task = CoordinatorTaskRef(conversationID: conversation, tailID: UUID(), seal: seal)
        let opening = CoordinatorTask(ref: task, backend: options[0].ref, opening: draft, active: true)
        let stamp = Data(repeating: 3, count: 32)
        let followUp = CoordinatorVoiceWire(id: UUID(), query: .draft("What about Tuesday?", context: .init(tasks: [opening])))
        let conflicting = CoordinatorVoiceWire(id: UUID(), query: .draft("What about Tuesday?", context: .init(tasks: [opening, opening])))
        XCTAssertThrowsError(try conflicting.message())
        let clue = CoordinatorVoiceWire(id: UUID(), query: .clue(original: draft, hint: "Boston", stamp: stamp))
        let cases: [(CoordinatorVoiceWire, Int?, CoordinatorTaskRef?, Bool)] = [
            (followUp, 1, task, true),
            (followUp, 0, .init(conversationID: task.conversationID, tailID: UUID(), seal: seal), false),
            (followUp, 0, .init(conversationID: task.conversationID, tailID: task.tailID), true),
            (followUp, 0, .init(conversationID: UUID(), tailID: task.tailID), true),
            (followUp, nil, nil, true),
            (clue, 0, task, false),
            (clue, 0, nil, true)
        ]
        for (request, index, ref, automatic) in cases {
            let result = CoordinatorVoiceAdvice(options: options, stamp: stamp, suggestion: index,
                                                task: ref, automatic: automatic)
            XCTAssertThrowsError(try request.receive(request.reply(.success(result))))
        }
    }

    func testKnownFocusMismatchRequiresConfirmationWithoutRequiringPhoneHistory() {
        let task = CoordinatorTaskRef(conversationID: UUID(), tailID: UUID())
        let opening = CoordinatorTask(ref: task, backend: "openclaw", opening: draft, active: true)
        let watch = CoordinatorTaskContext(tasks: [opening])
        let query = CoordinatorVoiceQuery.draft("And yesterday?", context: watch)
        XCTAssertTrue(query.permitsAutomaticRouting(phone: .empty))
        XCTAssertTrue(query.permitsAutomaticRouting(phone: watch))
        XCTAssertFalse(query.permitsAutomaticRouting(phone: nil))
        let incomplete = CoordinatorTaskContext(tasks: [opening], hasUnresolvedTasks: true)
        XCTAssertFalse(query.permitsAutomaticRouting(phone: incomplete))
        XCTAssertFalse(CoordinatorVoiceQuery.draft(draft, context: incomplete).permitsAutomaticRouting(phone: .empty))
        let newRequest = CoordinatorVoiceQuery.draft(draft)
        XCTAssertTrue(newRequest.permitsAutomaticRouting(phone: .empty))
        XCTAssertFalse(newRequest.permitsAutomaticRouting(phone: watch))
        XCTAssertFalse(newRequest.permitsAutomaticRouting(phone: incomplete))
        for id in [task.conversationID, UUID()] {
            let other = CoordinatorTaskRef(conversationID: id, tailID: UUID())
            let live = CoordinatorTask(ref: other, backend: opening.backend, opening: opening.opening, active: true)
            XCTAssertFalse(query.permitsAutomaticRouting(phone: .init(tasks: [live])))
        }
    }

    // CoordinatorIntent and its shortcut cards only ship on iOS and watchOS.
    #if os(iOS) || os(watchOS)
    func testInlineFollowUpNamesItsRecipientButKeepsItsPreviewOutOfVoiceAndReturnedText() {
        let task = CoordinatorTaskRef(conversationID: UUID(), tailID: UUID())
        var card = CoordinatorShortcutCard(.resume("Cedar", task), inline: true)
        card.taskPreview = draft
        XCTAssertEqual(card.offeredNames, ["Cedar"])
        XCTAssertTrue(card.detail.contains(CoordinatorShortcutCard.send("Cedar")))
        XCTAssertFalse(card.detail.contains("Run again"))
        XCTAssertFalse(card.spokenQuestion.contains(CoordinatorShortcutCard.send("Cedar")))
        XCTAssertFalse(card.spokenQuestion.contains(draft))
        XCTAssertFalse(card.text.contains(draft))
        XCTAssertFalse(CoordinatorShortcutCard(.sent("Cedar")).text.contains("new chat"))
    }

    func testTheSpokenPromptNeverReadsBackAnExecutablePhrase() {
        let ask = CoordinatorShortcutCard(.ask(["Beacon", "Cedar"]))
        let confirm = CoordinatorShortcutCard(.confirm("Cedar"))
        let repeatQuestion = CoordinatorShortcutCard(.ask(["Beacon", "Cedar"]), followUp: true)
        for card in [ask, confirm, repeatQuestion] {
            XCTAssertTrue(card.spokenQuestion.contains("Cedar"))
            XCTAssertFalse(card.spokenQuestion.contains("Send to Cedar"))
            XCTAssertFalse(card.spokenQuestion.contains("Send to Beacon"))
            XCTAssertFalse(card.spokenQuestion.contains(draft))
        }
        XCTAssertTrue(confirm.text.contains("Send to Cedar"))
        XCTAssertNotEqual(ask.text, repeatQuestion.text)
        XCTAssertTrue(repeatQuestion.spokenQuestion.contains(repeatQuestion.detail))
        XCTAssertTrue(CoordinatorShortcutCard(.sent("Cedar")).spokenQuestion.isEmpty)
    }
    #endif
}
