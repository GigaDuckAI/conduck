// SPDX-License-Identifier: Apache-2.0

// Simulate provider, settings and composer races on a single review. None of
// these tests reads a device credential or starts a gateway request.

import XCTest
@testable import Conduck

@MainActor
final class CoordinatorReviewTests: XCTestCase {
    private let work = RemoteAgentRef.builtin(.hermes)
    private let home = RemoteAgentRef.builtin(.openclaw)

    private func pick(_ index: Int) -> CoordinatorRoute {
        CoordinatorRoute(gatewayIndex: index, task: nil, canSendAutomatically: false)
    }

    private func candidate(_ ref: RemoteAgentRef, label: String = "Assistant",
                           token: String = "fixture", notes: String = "",
                           included: Bool = true) -> CoordinatorCandidate {
        let snapshot = SettingsManager.RemoteAgentSnapshot(
            backend: .openclaw, ref: ref, url: URL(string: "https://example.test")!,
            token: token, authScheme: .bearer, model: nil,
            certFingerprintHex: nil, activeSessionID: nil)
        let profile = CoordinatorProfile(included: included,
                                         capabilities: ref == work ? [.workCalendar, .workMail] : [.personal],
                                         notes: notes)
        return CoordinatorCandidate(snapshot: snapshot, name: label, profile: profile)
    }

    private func roster(_ items: [CoordinatorCandidate]? = nil, enabled: Bool = true,
                        pro: Bool = true, key: String? = "fixture") -> CoordinatorRoster {
        CoordinatorRoster(enabled: enabled, hasPro: pro, token: key,
                          candidates: items ?? [candidate(work), candidate(home)])
    }

    func testOnlyChosenCapabilitiesAndNotesGoIntoTheDecision() async {
        let input = roster([candidate(work, label: "Private name", notes: "  Sales team  "),
                            candidate(home), candidate(.custom(UUID()), included: false)])
        var lookups = 0
        let review = CoordinatorReview(draft: "  My next meeting?  ", load: { input }) { text, current, _ in
            let roles = current.eligible.compactMap(\.role)
            lookups += 1
            XCTAssertEqual(text, "My next meeting?")
            XCTAssertEqual(roles, ["Work email. Work calendar. Sales team", "Personal calendar."])
            return self.pick(0)
        }
        await review.find()
        await review.find()
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(review.phase, .ready)
        XCTAssertEqual(review.selection?.ref, work)
        review.choose(.init(ref: home))
        XCTAssertEqual(review.suggested?.ref, work)
        var calls = 0
        let staleTap = await review.send(to: .init(ref: work), ifCurrent: { true }) { _, _, _ in
            XCTFail("The button still named the previous selection")
            return true
        }
        XCTAssertFalse(staleTap)
        let accepted = await review.send(to: .init(ref: home), ifCurrent: { true }) { text, snap, _ in
            calls += 1
            XCTAssertEqual(text, "My next meeting?")
            XCTAssertEqual(snap.ref, self.home)
            let duplicate = await review.send(to: .init(ref: self.home), ifCurrent: { true }) { _, _, _ in
                XCTFail("No double dispatch"); return true
            }
            XCTAssertFalse(duplicate)
            return true
        }
        XCTAssertTrue(accepted)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(review.phase, .closed)
    }

    func testHostedLaneCannotAcquireToolsFromCapabilities() {
        let p = CoordinatorProfile(included: true, capabilities: [.workMail, .writing, .code])
        let ref = RemoteAgentRef.builtin(.openrouter)
        XCTAssertEqual(p.normalized(for: ref).capabilities, [.writing])
        XCTAssertTrue(p.role(for: ref)?.contains("No tools") == true)
        XCTAssertNil(CoordinatorProfile(included: true, capabilities: [.smartHome]).role(for: ref))
        let custom = CoordinatorProfile(included: true, notes: "Only the boat rental project")
        XCTAssertEqual(custom.role(for: .custom(UUID())), "Only the boat rental project")
        XCTAssertNil(CoordinatorProfile(included: true, notes: "   ").role(for: work))
    }

    func testMatchingNamesAreDisambiguatedAndIdenticalRolesAreBlocked() {
        let custom = candidate(.custom(UUID()), label: "Assistant · 1")
        let all = roster([candidate(work), candidate(home), custom])
        XCTAssertEqual(Set(all.candidates.map(\.name)).count, 3)
        XCTAssertEqual(all.issue, .duplicate)
        XCTAssertEqual(roster([candidate(work), candidate(home, included: false)]).issue, .tooFew)
        XCTAssertNil(roster().issue)
    }

    func testSetupFailuresNeverCallProvider() async {
        let many = (0...CoordinatorClient.maxRoleCount).map { candidate(.custom(UUID()), notes: String($0)) }
        for unavailable in [roster(enabled: false), roster(pro: false), roster(key: nil),
                            roster([candidate(work)]), roster(many), roster([candidate(home), candidate(home)])] {
            let review = CoordinatorReview(draft: "Test", load: { unavailable }) { _, _, _ in
                XCTFail("Must not contact provider")
                return nil
            }
            await review.find()
            guard case .setup = review.phase else { return XCTFail("Expected setup") }
        }
    }

    func testAskNetworkFailureAndUnknownOptionNeverBecomeDefaultSends() async {
        let input = roster()
        for value in [nil, 9, -1] as [Int?] {
            let review = CoordinatorReview(draft: "Tomorrow?", load: { input }) { _, _, _ in
                if value == -1 { throw CoordinatorClientError.unavailable }
                return value.map(self.pick)
            }
            await review.find()
            guard case .manual = review.phase else { return XCTFail("Expected a manual choice") }
            XCTAssertNil(review.selection)
            let sent = await review.send(to: .init(ref: work), ifCurrent: { true }) { _, _, _ in XCTFail(); return true }
            XCTAssertFalse(sent)
            review.choose(.init(ref: .custom(UUID())))
            XCTAssertNil(review.selection)
            review.choose(.init(ref: work))
            XCTAssertEqual(review.selection?.ref, work)
        }
    }

    func testStaleLookupAndCancelledReviewCannotBeRevived() async {
        let before = roster()
        var after = before
        let review = CoordinatorReview(draft: "Find a meeting", load: { after }) { _, _, _ in
            after = self.roster([self.candidate(self.home), self.candidate(self.work)])
            return self.pick(0)
        }
        await review.find()
        XCTAssertEqual(review.phase, .stale)
        XCTAssertNil(review.selected)
        weak var pending: CoordinatorReview?
        let cancelled = CoordinatorReview(draft: "Find a meeting", load: { before }) { _, _, _ in
            pending?.invalidate()
            return self.pick(1)
        }
        pending = cancelled
        await cancelled.find()
        XCTAssertEqual(cancelled.phase, .stale)
        XCTAssertTrue(cancelled.choices.isEmpty)
    }

    func testRevalidationCatchesEditedDraftReplacedSlotNewRolesOrLostAccess() async {
        let initial = roster()
        let changed = [roster(enabled: false), roster(pro: false), roster(key: "another"),
                       roster([candidate(work, token: "changed"), candidate(home)]),
                       roster([candidate(work), candidate(home, notes: "Different project")]),
                       roster([candidate(work, label: "Renamed"), candidate(home)]), initial]
        for (index, current) in changed.enumerated() {
            var reads = 0
            let review = CoordinatorReview(draft: "My meeting", load: {
                reads += 1
                return reads < 4 ? initial : current
            }) { _, _, _ in self.pick(0) }
            await review.find()
            XCTAssertEqual(review.phase, .ready)
            let sent = await review.send(to: .init(ref: work), ifCurrent: { index != changed.count - 1 }) { _, _, _ in
                XCTFail("Stale review reached host")
                return true
            }
            XCTAssertFalse(sent)
            XCTAssertEqual(review.phase, .stale)
        }
    }
}
