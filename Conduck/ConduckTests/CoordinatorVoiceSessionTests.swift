// SPDX-License-Identifier: Apache-2.0

// Separate invocations share only an isolated on-disk draft. The phone and
// Watch adapters are represented by a fake roster, classifier and send sink.
// In particular no test here exercises a microphone, shortcut or actual TTS.

import XCTest
@testable import Conduck

@MainActor
final class CoordinatorVoiceSessionTests: XCTestCase {
    @MainActor private final class Rig {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var date = Date(timeIntervalSinceReferenceDate: 700_000_000)
        var language: AppLanguage = .english
        var options = [
            CoordinatorVoiceOption(ref: "first", name: "Beacon", destination: Data(repeating: 1, count: 32)),
            CoordinatorVoiceOption(ref: "second", name: "Cedar", destination: Data(repeating: 2, count: 32))
        ]
        var stamp = Data(repeating: 9, count: 32)
        var suggestion: Int?
        var task: CoordinatorTaskRef?
        var automatic = false
        var pending: CoordinatorPendingStore.Draft?
        var submissions: [String?] = []
        var hints: [(String, String, Data)] = []
        var dispatches: [(String, CoordinatorVoiceOption, CoordinatorTaskRef?, Bool)] = []
        var duringConsult: (() async throws -> Void)?
        var duringClarify: (() async throws -> Void)?
        var duringSend: (() async throws -> Void)?
        lazy var session = reopen()

        func reopen() -> CoordinatorVoiceSession {
            CoordinatorVoiceSession(store: .init(directory: directory),
                                    now: { [unowned self] in date },
                                    language: { [unowned self] in language })
        }

        func expect(_ input: String, _ expected: CoordinatorVoiceResult,
                    on other: CoordinatorVoiceSession? = nil,
                    origin: CoordinatorVoiceSession.Origin = .shortcut,
                    file: StaticString = #filePath, line: UInt = #line) async {
            let result = await (other ?? session).run(input, origin: origin, reportPending: {
                self.pending = $0
            }, consult: { text in
                self.submissions.append(text)
                try await self.duringConsult?()
                return CoordinatorVoiceAdvice(options: self.options, stamp: self.stamp,
                                              suggestion: text == nil ? nil : self.suggestion,
                                              task: text == nil ? nil : self.task,
                                              automatic: text != nil && self.automatic && self.suggestion != nil)
            }, clarify: { draft, clue, previous in
                self.hints.append((draft, clue, previous))
                try await self.duringClarify?()
                return CoordinatorVoiceAdvice(options: self.options, stamp: self.stamp,
                                              suggestion: self.suggestion)
            }, send: { draft, option, task, automatic in
                self.dispatches.append((draft, option, task, automatic))
                try await self.duringSend?()
                return UUID()
            })
            XCTAssertEqual(result, expected, file: file, line: line)
        }
    }

    private let draft = "Tell the office server to check   yesterday’s logs."
    private let ask = CoordinatorVoiceResult.ask(["Beacon", "Cedar"])

    private func rig() -> Rig {
        let rig = Rig()
        let directory = rig.directory
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return rig
    }

    func testTwoPressesAcrossRelaunchSendTheOriginalExactlyOnce() async throws {
        let r = rig()
        await r.expect("  " + draft + "\n", ask)
        XCTAssertTrue(r.dispatches.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(at: r.directory, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first { $0.pathExtension == "json" })
        let data = try Data(contentsOf: file)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(record.keys), ["text", "stamp", "started"])
        XCTAssertEqual(record["text"] as? String, draft)
        r.session = r.reopen()
        await r.expect("  SEND   to Cedar. ", .sent("Cedar"))
        await r.expect("Send to Cedar", .noPending)
        XCTAssertEqual(r.submissions, [draft, nil])
        XCTAssertTrue(r.hints.isEmpty)
        XCTAssertEqual(r.dispatches.map(\.0), [draft])
        XCTAssertEqual(r.dispatches.first?.1, r.options[1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testNaturalClueRescoresForDestinationOnlyAndCannotRewriteTheDraft() async {
        let r = rig()
        await r.expect(draft, ask)
        r.suggestion = 1
        await r.expect("The one in Oslo.", .confirm("Cedar"))
        XCTAssertEqual(r.hints.count, 1)
        XCTAssertEqual(r.hints.first?.0, draft)
        XCTAssertEqual(r.hints.first?.1, "The one in Oslo.")
        XCTAssertEqual(r.hints.first?.2, r.stamp)
        XCTAssertTrue(r.dispatches.isEmpty)
        await r.expect("Send to Cedar", .sent("Cedar"))
        XCTAssertEqual(r.dispatches.map(\.0), [draft])
    }

    func testAutomaticFirstPressRechecksWithoutAnotherModelCallAndPreservesTheTask() async {
        let r = rig()
        r.automatic = true
        r.suggestion = 0
        await r.expect(draft, .sent("Beacon"))
        await r.expect("Send to Beacon", .noPending)
        let task = CoordinatorTaskRef(conversationID: UUID(), tailID: UUID())
        r.task = task
        await r.expect("And on Friday?", .sent("Beacon"), on: r.reopen())
        XCTAssertEqual(r.submissions, [draft, nil, "And on Friday?", nil])
        XCTAssertEqual(r.dispatches.map(\.0), [draft, "And on Friday?"])
        XCTAssertEqual(r.dispatches.map(\.2), [nil, task])
        XCTAssertEqual(r.dispatches.map(\.3), [true, true])
        XCTAssertNil(r.pending)
    }

    func testAutomaticModeStillHoldsAfterAQuestionOrLateControl() async {
        let r = rig()
        r.automatic = true
        await r.expect(draft, ask)
        r.suggestion = 1
        await r.expect("The one in Oslo.", .confirm("Cedar"))
        await r.expect("Cedar", .confirm("Cedar"))
        XCTAssertTrue(r.dispatches.isEmpty)
        await r.expect("Send to Cedar", .sent("Cedar"))
        XCTAssertEqual(r.dispatches.map(\.3), [false])
        await r.expect("Send to Cedar", .noPending)
        await r.expect("Yes!", .noPending)
        await r.expect("Cedar", .confirm("Cedar"))
        await r.expect("Cancel", .cancelled)
        await r.expect("Don't send anything", .confirm("Cedar"))
        await r.expect("Cancel", .cancelled)
        XCTAssertEqual(r.dispatches.map(\.0), [draft])
    }

    func testAutomaticModeDoesNotUseAnOldRosterOrAStaleTask() async {
        let r = rig()
        r.automatic = true
        r.suggestion = 0
        r.duringConsult = { [unowned r] in
            if r.submissions.count == 2 { r.stamp = Data(repeating: 2, count: 32) }
        }
        await r.expect(draft, .changed)
        XCTAssertTrue(r.dispatches.isEmpty)
        XCTAssertNil(r.pending)
        r.task = .init(conversationID: UUID(), tailID: UUID())
        r.duringSend = { throw CoordinatorVoiceProblem.changed }
        await r.expect("And yesterday?", .changed)
        await r.expect("Send to Beacon", .noPending)
        XCTAssertNil(r.pending)
    }

    func testFollowUpSurvivesProcessRestartAndCannotBeReboundByNameOrByAClue() async {
        let r = rig()
        let task = CoordinatorTaskRef(conversationID: UUID(), tailID: UUID())
        let prompt = CoordinatorVoiceResult.resume("Cedar", task)
        r.task = task
        r.suggestion = 1
        await r.expect("And yesterday?", prompt)
        r.session = r.reopen()
        await r.expect("Send to Beacon", prompt)
        await r.expect("Use Beacon", prompt)
        await r.expect("The one in Boston.", prompt)
        XCTAssertTrue(r.dispatches.isEmpty)
        XCTAssertTrue(r.hints.isEmpty)
        await r.expect("Send to Cedar", .sent("Cedar"))
        XCTAssertEqual(r.dispatches.map(\.0), ["And yesterday?"])
        XCTAssertEqual(r.dispatches.map(\.2), [task])
        XCTAssertEqual(r.dispatches.map(\.3), [false])
        await r.expect("Send to Cedar", .noPending)
    }

    func testRemovingOrChangingACachedTaskCannotAuthorizeANewTask() async throws {
        let r = rig()
        let task = CoordinatorTaskRef(conversationID: UUID(), tailID: UUID())
        r.task = task
        r.suggestion = 1
        let store = CoordinatorPendingStore(directory: r.directory)
        for remove in [false, true] {
            await r.expect("And yesterday?", .resume("Cedar", task))
            do {
                let lease = try store.acquire()
                var draft = try XCTUnwrap(try lease.read())
                draft.continuation = remove ? nil : .init(recipient: r.options[0].ref, task: task)
                try lease.save(draft)
            }
            await r.expect("Send to Cedar", .changed, on: r.reopen())
            XCTAssertNil(r.pending)
        }
        XCTAssertTrue(r.dispatches.isEmpty)
    }

    func testStaleInlineButtonsCannotAffectADifferentShortcutQuestion() async throws {
        let r = rig()
        await r.expect(draft, ask, origin: .inline(matching: nil))
        let displayed = try XCTUnwrap(r.pending)
        await r.expect("Cancel", .cancelled)
        await r.expect("Check the queue", ask)
        let fresh = try XCTUnwrap(r.pending)
        await r.expect("Send to Beacon", .changed, origin: .inline(matching: displayed))
        await r.expect("Cancel", .changed, origin: .inline(matching: displayed))
        await r.expect("New typed request", .changed, origin: .inline(matching: nil))
        XCTAssertEqual(r.pending, fresh)
        XCTAssertTrue(r.dispatches.isEmpty)
        await r.expect("Send to Beacon", .sent("Beacon"), origin: .inline(matching: fresh))
        XCTAssertEqual(r.dispatches.map(\.0), ["Check the queue"])
        XCTAssertNil(r.pending)
    }

    func testLocalControlsAndConflictingNamesNeverReachTheModelOrSend() async {
        let r = rig()
        r.suggestion = 0
        await r.expect(draft, .confirm("Beacon"))
        for reply in ["Cedar", "I mean Cedar", "Use Cedar, please.", "The Cedar server"] {
            await r.expect(reply, .confirm("Cedar"))
        }
        for reply in ["Yes.", "No", "Send it.", "Send to Cedar?", "Send to Cedarwood.",
                      "Send to Cedar, wait, cancel.", "Cedar and Beacon", "Don't send it.",
                      "Send to Beak On", "Cedar, the one in Boston.", "Enviar a Beacon.",
                      "Stop", "The one in Oslo, but wait.", "ボストンだけど、今は送信しないで。",
                      "Boston, only if the backup finished.", "The bread shop, unless it’s a spare tire."] {
            await r.expect(reply, ask)
        }
        await r.expect("Cancel.", .cancelled)
        await r.expect("Send to Cedar.", .noPending)
        XCTAssertEqual(r.submissions.compactMap { $0 }, [draft])
        XCTAssertTrue(r.hints.isEmpty)
        XCTAssertTrue(r.dispatches.isEmpty)
    }

    func testCommandsUseLocalizedTemplatesAndReserveOtherLanguagesAfterExpiry() async {
        let r = rig()
        let cases: [(AppLanguage, String, String, String)] = [
            (.english, "I meant Beacon", "Send to Beacon!", "Cancel"),
            (.spanish, "Me refería a Beacon.", "Enviar a Beacon.", "Cancelar"),
            (.japanese, "Beaconを使ってください。", "Beacon に送信。", "キャンセル"),
            (.chinese, "我想用的是Beacon。", "发送到 Beacon。", "取消")
        ]
        for (locale, alias, command, cancel) in cases {
            r.language = locale
            await r.expect(draft, ask)
            await r.expect(alias, .confirm("Beacon"))
            await r.expect(command, .sent("Beacon"))
            await r.expect(draft, ask)
            await r.expect(cancel, .cancelled)
            r.language = locale == .english ? .spanish : .english
            await r.expect(command, .noPending)
            await r.expect(cancel, .noPending)
        }
        XCTAssertEqual(r.dispatches.count, cases.count)
        XCTAssertTrue(r.hints.isEmpty)
    }

    func testDeadlineSurvivesReopeningAndDoesNotSlideWithEachHint() async {
        let r = rig()
        await r.expect(draft, ask)
        r.date.addTimeInterval(119)
        await r.expect("Beacon", .confirm("Beacon"))
        r.session = r.reopen()
        r.date.addTimeInterval(1)
        await r.expect("Send to Beacon", .expired)
        await r.expect("Send to Beacon", .noPending)
        await r.expect(draft, ask)
        r.date.addTimeInterval(-1)
        await r.expect("Send to Beacon", .expired)
        await r.expect(draft, ask)
        r.date.addTimeInterval(3600)
        await r.expect("A fresh request.", ask)
        r.date.addTimeInterval(121)
        r.session.sweep()
        await r.expect("Send to Beacon", .noPending)
        XCTAssertEqual(r.submissions.compactMap { $0 }, [draft, draft, draft, "A fresh request."])
        XCTAssertTrue(r.dispatches.isEmpty)
    }

    func testExpiryAndCancellationDuringConsultationCannotReviveARequest() async {
        let r = rig()
        await r.expect(draft, ask)
        r.duringConsult = { [unowned r] in r.date.addTimeInterval(120) }
        await r.expect("Send to Beacon", .expired)
        r.duringConsult = { [unowned r] in r.session.cancel() }
        await r.expect(draft, .cancelled)
        r.duringConsult = nil
        await r.expect("Send to Beacon", .noPending)
        await r.expect(draft, ask)
        r.duringClarify = { [unowned r] in r.session.cancel() }
        await r.expect("The one in Oslo", .cancelled)
        await r.expect("Send to Beacon", .noPending)
        XCTAssertTrue(r.dispatches.isEmpty)
    }

    func testAnInterruptedFollowUpCannotLeaveACancelledDraftArmed() async {
        let r = rig()
        await r.expect(draft, ask)
        r.duringConsult = { throw CancellationError() }
        await r.expect("Send to Cedar", .cancelled)
        r.duringConsult = nil
        await r.expect("Send to Cedar", .noPending, on: r.reopen())
        await r.expect(draft, ask)
        r.duringClarify = { throw CancellationError() }
        await r.expect("The one in Oslo", .cancelled)
        await r.expect("Send to Cedar", .noPending, on: r.reopen())
        XCTAssertTrue(r.dispatches.isEmpty)
    }

    func testChangedSettingsOrConfigurationInvalidateBeforeDisclosureAndBeforeSend() async {
        let r = rig()
        await r.expect(draft, ask)
        r.stamp = Data(repeating: 8, count: 32)
        await r.expect("The one in Oslo", .changed)
        XCTAssertTrue(r.hints.isEmpty)
        await r.expect(draft, ask)
        r.options.reverse()
        await r.expect("Send to Beacon", .changed)
        r.options.reverse()
        await r.expect(draft, ask)
        r.options[0] = .init(ref: "first", name: "Beacon", destination: Data(repeating: 3, count: 32))
        await r.expect("Send to Beacon", .changed)
        await r.expect(draft, ask)
        r.language = .spanish
        await r.expect("Enviar a Beacon", .changed)
        await r.expect(draft, ask)
        r.duringClarify = { [unowned r] in r.stamp = Data(repeating: 7, count: 32) }
        await r.expect("El de Boston", .changed)
        await r.expect("Enviar a Beacon", .noPending)
        await r.expect(draft, ask)
        r.duringConsult = { throw CoordinatorVoiceProblem.setup }
        await r.expect("Enviar a Beacon", .unavailable)
        r.duringConsult = nil
        await r.expect("Enviar a Beacon", .noPending)
        XCTAssertTrue(r.dispatches.isEmpty)
    }

    func testDuplicateOrCommandLikeNamesFailClosed() async {
        let r = rig()
        for unsafe in ["beaCON", "Bea-con", "Send to Beacon", "Cancel", "Stop", "取消",
                       "Beacon please", "Beacon cancel", "Beacon stop", "Beacon no", "Use Beacon"] {
            r.options[1] = .init(ref: "second", name: unsafe, destination: Data(repeating: 2, count: 32))
            await r.expect(draft, .changed)
            await r.expect("Send to Beacon", .noPending)
        }
        XCTAssertTrue(r.dispatches.isEmpty)
        XCTAssertTrue(CoordinatorVoiceSession.canUse(["Office Boston", "Office Oslo"]))
    }

    func testRacingPressAndDispatchFailureCannotReclaimOneDraft() async {
        let r = rig()
        let other = r.reopen()
        r.duringConsult = { [unowned r] in
            await r.expect("Another task", .busy)
            await r.expect("Send to Beacon", .busy, on: other)
        }
        await r.expect(draft, ask)
        r.duringConsult = nil
        r.duringSend = { [unowned r] in
            await r.expect("Send to Beacon", .busy)
            await r.expect("Send to Beacon", .busy, on: other)
            throw URLError(.timedOut)
        }
        await r.expect("Send to Beacon", .failed)
        await r.expect("Send to Beacon", .noPending, on: other)
        XCTAssertEqual(r.dispatches.count, 1)
    }

    func testUnreadableOrMalformedPendingStateNeverBecomesAFreshRequest() async throws {
        let r = rig()
        await r.expect(draft, ask)
        let files = try FileManager.default.contentsOfDirectory(at: r.directory, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first { $0.pathExtension == "json" })
        try Data("{".utf8).write(to: file)
        await r.expect("The one in Boston", .changed)
        await r.expect("Send to Beacon", .noPending)
        r.duringConsult = { throw URLError(.notConnectedToInternet) }
        await r.expect(draft, .unavailable)
        await r.expect("Send to Beacon", .noPending)
        XCTAssertEqual(r.submissions, [draft, draft])
        XCTAssertTrue(r.dispatches.isEmpty)
    }
}
