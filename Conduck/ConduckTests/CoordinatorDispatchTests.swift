// SPDX-License-Identifier: Apache-2.0

// Verify mapping from anonymous provider choices to real tasks. No
// credentials, device storage or networking are involved.

import XCTest
@testable import Conduck

@MainActor
final class CoordinatorDispatchTests: XCTestCase {
    private func roster(automatic: Bool = true, model: String = "default") -> CoordinatorRoster {
        let options: [CoordinatorCandidate] = [RemoteAgentBackend.openclaw, .hermes].map { backend in
            let snapshot = SettingsManager.RemoteAgentSnapshot(
                backend: backend, ref: .builtin(backend), url: URL(string: "https://gateway.example.test")!,
                token: nil, authScheme: .none, model: model,
                certFingerprintHex: nil, activeSessionID: nil
            )
            return CoordinatorCandidate(snapshot: snapshot, name: backend.rawValue,
                 profile: CoordinatorProfile(included: true, capabilities: [backend == .openclaw ? .code : .personal]))
        }
        return CoordinatorRoster(enabled: true, token: "fixture", candidates: options, automatic: automatic)
    }

    private func task(_ option: CoordinatorCandidate, _ text: String, active: Bool = true) -> CoordinatorTask {
        let id = UUID()
        let seal = CoordinatorTasks.seal(id: id, snapshot: option.snapshot)
        return CoordinatorTask(ref: .init(conversationID: id, tailID: UUID(), seal: seal),
                               backend: option.ref.rawString, opening: text, active: active)
    }

    func testReturningToAJobOnTheSameGatewayNeverUsesTheLatestTaskByDefault() throws {
        let roster = roster()
        let first = task(roster.eligible[0], "Inspect the build log")
        let older = task(roster.eligible[0], "Check free disk space", active: false)
        let context = CoordinatorTaskContext(tasks: [first, older])
        let table = try CoordinatorRouter.Table(roster: roster, context: context)
        XCTAssertEqual(table.resolve(.init(index: 3, probability: 0.99)),
                       .init(gatewayIndex: 0, task: older.ref, canSendAutomatically: true))
        XCTAssertEqual(table.resolve(.init(index: 2, probability: 0.92)),
                       .init(gatewayIndex: 0, task: first.ref, canSendAutomatically: false))
        XCTAssertNil(table.resolve(.init(index: 3, probability: 0.89)))
        XCTAssertNil(table.resolve(.init(index: 4, probability: 1)))
        XCTAssertNil(table.resolve(nil))
        let explicit = try CoordinatorRouter.Table(roster: self.roster(automatic: false), context: context)
        XCTAssertEqual(explicit.resolve(.init(index: 3, probability: 1))?.canSendAutomatically, false)
        XCTAssertEqual(table.resolve(.init(index: 0, probability: 1)),
                       .init(gatewayIndex: 0, task: nil, canSendAutomatically: true))
    }

    func testDuplicateOpeningsAndChangedProfilesCannotTriggerAutomaticContinuation() throws {
        let roster = roster()
        let first = task(roster.eligible[1], "Schedule")
        let another = task(roster.eligible[1], "Schedule", active: false)
        let tasks = CoordinatorTaskContext(tasks: [first, another])
        let table = try CoordinatorRouter.Table(roster: roster, context: tasks)
        XCTAssertNil(table.resolve(.init(index: 2, probability: 1)))
        let changed = try CoordinatorRouter.Table(roster: self.roster(model: "different"), context: tasks)
        XCTAssertTrue(changed.topics.isEmpty)
        XCTAssertEqual(changed.resolve(.init(index: 0, probability: 1))?.canSendAutomatically, false)
    }

    func testTaskRequestDisclosesOnlyExcerptAndRoleAndNoGatewayOrThreadID() throws {
        let draft = "And yesterday?"
        let roster = roster()
        let secret = String(repeating: "private after first line", count: 40)
        let item = task(roster.eligible[0], CoordinatorTask.excerpt("Disk space?\n    " + String(repeating: "a", count: 99) + secret))
        let table = try CoordinatorRouter.Table(roster: roster, context: .init(tasks: [item]))
        let request = try CoordinatorClient.taskRequest(text: draft, roles: roster.eligible.compactMap(\.role),
                                                        tasks: table.topics, token: "fixture")
        let body = try XCTUnwrap(request.httpBody)
        let raw = String(decoding: body, as: UTF8.self)
        XCTAssertEqual(item.opening.count, 96)
        for text in [secret, "private after", item.ref.tailID.uuidString, item.backend, try XCTUnwrap(item.ref.seal)] {
            XCTAssertFalse(raw.contains(text))
        }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["state"] as? String, "Task 1 (role A): \(item.opening)\nFOCUS: Task 1\nMESSAGE: \(draft)")
    }

    func testExplicitReplyBypassesProviderAndCannotBeTransferredToAnotherGateway() async {
        let roster = roster(automatic: false)
        let item = task(roster.eligible[0], "Inspect build")
        let review = CoordinatorReview(draft: "And yesterday?", load: { roster }) { _, _, _ in
            XCTFail("Pinned reply was sent for routing")
            return nil
        }
        await review.find(replyingTo: item)
        XCTAssertTrue(review.submitImmediately)
        review.choose(.init(ref: roster.eligible[1].ref, task: item.ref))
        XCTAssertEqual(review.selection, .init(ref: roster.eligible[0].ref, task: item.ref))
        let wrong = await review.send(to: .init(ref: roster.eligible[0].ref), ifCurrent: { true }) { _,_,_ in
            XCTFail("Dropped task")
            return true
        }
        XCTAssertFalse(wrong)
    }

    func testAutomaticChoiceHoldsWhenFocusChangedDuringLookup() async {
        let roster = roster()
        let item = task(roster.eligible[1], "My appointments")
        var state = CoordinatorTaskContext(tasks: [item])
        let review = CoordinatorReview(draft: "And Friday?", load: { roster }, context: { state }) { _,_,_ in
            state = .empty
            return .init(gatewayIndex: 1, task: item.ref, canSendAutomatically: true)
        }
        await review.find()
        let sent = await review.send(to: .init(ref: roster.eligible[1].ref, task: item.ref), ifCurrent: { true }) { _,_,_ in
            XCTFail("Obsolete route")
            return true
        }
        XCTAssertFalse(sent)
        XCTAssertEqual(review.phase, .stale)
    }

    func testOptOutDuringHistoryReadStopsDisclosureBeforeTheModel() async {
        var current = roster()
        let review = CoordinatorReview(draft: "Check backup", load: { current }, context: {
            current = CoordinatorRoster(enabled: false, token: nil, candidates: [])
            return .empty
        }) { _,_,_ in
            XCTFail("User disabled Coordinator while task context was loading")
            return nil
        }
        await review.find()
        XCTAssertEqual(review.phase, .stale)
    }

    func testOmittingAnUnsettledTaskPreventsAutomaticRouting() throws {
        let table = try CoordinatorRouter.Table(roster: roster(), context: .init(tasks: [], hasUnresolvedTasks: true))
        let result = try XCTUnwrap(table.resolve(.init(index: 1, probability: 1)))
        XCTAssertFalse(result.canSendAutomatically)
    }

    func testDuplicateConnectionNameCannotBeRoutedToAThirdDestination() {
        let options = roster().eligible
        let people = options.map { CoordinatorCandidate(snapshot: $0.snapshot, name: "Home", profile: $0.profile) }
        let other = SettingsManager.RemoteAgentSnapshot(
            backend: .openrouter, ref: .builtin(.openrouter), url: URL(string: "https://example.test")!,
            token: "fixture", authScheme: .bearer, model: "example",
            certFingerprintHex: nil, activeSessionID: nil)
        let roster = CoordinatorRoster(enabled: true, token: "fixture", candidates: people + [
            CoordinatorCandidate(snapshot: other, name: "Work", profile: .init(included: true, capabilities: [.writing]))
        ], automatic: true)
        XCTAssertEqual(roster.eligible.count, 3)
        XCTAssertNotEqual(roster.eligible[0].name, roster.eligible[1].name)
        let route = CoordinatorRoute(gatewayIndex: 2, task: nil, canSendAutomatically: true)
        XCTAssertFalse(CoordinatorRouter.agreesWithNames(route, text: "Ask Home", roster: roster))
        XCTAssertTrue(CoordinatorRouter.agreesWithNames(route, text: "Ask Work", roster: roster))
    }

    func testLongConnectionNameLeavesVoiceUsable() {
        let agent = roster().eligible[1]
        let named = CoordinatorCandidate(snapshot: agent.snapshot, name: "Personal research models", profile: agent.profile)
        XCTAssertEqual(named.name, "Personal research models")
        XCTAssertEqual(named.voiceName, "Hermes")
        XCTAssertNotNil(CoordinatorVoiceOption(candidate: named))
    }

    func testConflictingNamedRecipientCannotBeOverruledByAModelChoice() {
        let options = roster()
        let office = CoordinatorRoute(gatewayIndex: 0, task: nil, canSendAutomatically: true)
        XCTAssertFalse(CoordinatorRouter.agreesWithNames(office, text: "Ask HERMES, please.", roster: options))
        XCTAssertTrue(CoordinatorRouter.agreesWithNames(office, text: "Ask OpenClaw.", roster: options))
        XCTAssertTrue(CoordinatorRouter.agreesWithNames(office, text: "Check hermesville.local", roster: options))

        let pi = CoordinatorCandidate(snapshot: options.eligible[1].snapshot, name: "Pi",
                                      profile: options.eligible[1].profile)
        let mixed = CoordinatorRoster(enabled: true, token: "fixture",
                                      candidates: [options.eligible[0], pi], automatic: true)
        for text in ["请让Pi检查日志", "Ｐｉにログを確認して", "Consultarlo con Pi, por favor."] {
            XCTAssertFalse(CoordinatorRouter.agreesWithNames(office, text: text, roster: mixed))
        }
        XCTAssertTrue(CoordinatorRouter.agreesWithNames(office, text: "Show my pictures", roster: mixed))
    }
}
