// SPDX-License-Identifier: Apache-2.0

// Exercise the quiet-window boundaries without calling StoreKit, waiting on
// wall time, or writing to device storage.

import XCTest
@testable import Conduck

@MainActor
final class AppReviewActivityTests: XCTestCase {
    private let owner = UUID()

    func testOpeningOrReturningToAnIdleWindowCannotRequestAReview() throws {
        let session = AppReviewSession()
        session.beginVisit(eligible: false)
        session.completed(.reply, owner: owner)
        XCTAssertNil(session.pending)
        session.beginVisit(eligible: true)
        XCTAssertNil(session.pending)
        session.completed(.reply, owner: owner)
        XCTAssertEqual(try XCTUnwrap(session.pending).milestone.quietPeriod, .seconds(25))
        session.endVisit()
        session.completed(.playback, owner: owner)
        session.beginVisit(eligible: true)
        XCTAssertNil(session.pending)
    }

    func testInterruptionDiscardsTheOpportunityAndANewTaskCanQualify() async throws {
        let session = AppReviewSession()
        session.beginVisit(eligible: true)
        session.completed(.reply, owner: owner)
        let old = try XCTUnwrap(session.pending)
        session.cancel()
        await session.requestIfQuiet(old, canPresent: { true }, isProduction: {
            XCTFail("An interrupted request must not query the store")
            return true
        }, request: { XCTFail() })
        XCTAssertNil(session.pending)

        session.completed(.workSave, owner: owner)
        let saved = try XCTUnwrap(session.pending)
        XCTAssertEqual(saved.milestone.quietPeriod, .seconds(8))
        var count = 0
        await session.requestIfQuiet(saved, canPresent: { true }, isProduction: { true }) { count += 1 }
        session.completed(.playback, owner: owner)
        XCTAssertNil(session.pending)
        XCTAssertEqual(count, 1)
    }

    func testSuspendedStoreCheckCannotStealAReplacementInAnotherSurface() async throws {
        let session = AppReviewSession()
        session.beginVisit(eligible: true)
        session.completed(.reply, owner: owner)
        let old = try XCTUnwrap(session.pending)
        let nextOwner = UUID()
        await session.requestIfQuiet(old, canPresent: { true }, isProduction: {
            session.completed(.playback, owner: nextOwner)
            session.cancel(owner: self.owner)
            return true
        }, request: { XCTFail() })
        let next = try XCTUnwrap(session.pending)
        XCTAssertEqual(next.owner, nextOwner)
        XCTAssertEqual(next.milestone.quietPeriod, .seconds(8))
        session.cancel(owner: nextOwner)
        XCTAssertNil(session.pending)
    }

    func testRechecksPresentationAfterLookupAndRejectsNonProduction() async throws {
        let session = AppReviewSession()
        session.beginVisit(eligible: true)
        session.completed(.reply, owner: owner)
        let first = try XCTUnwrap(session.pending)
        var clear = true
        await session.requestIfQuiet(first, canPresent: { clear }, isProduction: {
            clear = false
            return true
        }, request: { XCTFail() })
        XCTAssertNil(session.pending)
        session.completed(.reply, owner: owner)
        let next = try XCTUnwrap(session.pending)
        await session.requestIfQuiet(next, canPresent: { true }, isProduction: { false },
                                     request: { XCTFail() })
        session.completed(.workSave, owner: owner)
        XCTAssertNil(session.pending)
    }

    func testOnlyMatchingLocalDeliveryCanQualifyEvenAfterTurnTeardown() {
        var tracker = AppReviewReplyTracker()
        let reply = UUID()
        XCTAssertFalse(tracker.observe(active: true, live: nil, delivered: UUID()))
        XCTAssertFalse(tracker.observe(active: true, live: reply, delivered: nil))
        XCTAssertFalse(tracker.observe(active: true, live: nil, delivered: UUID()))
        XCTAssertTrue(tracker.observe(active: true, live: nil, delivered: reply))
        XCTAssertFalse(tracker.observe(active: true, live: nil, delivered: reply))
        let hidden = UUID()
        XCTAssertFalse(tracker.observe(active: true, live: hidden, delivered: nil))
        XCTAssertFalse(tracker.observe(active: false, live: nil, delivered: hidden))
        XCTAssertFalse(tracker.observe(active: true, live: nil, delivered: hidden))
    }

    func testSaveToWorkExcludesDuplicatesAndIncompleteCaptures() {
        func notice(failed: Int = 0, refused: Int = 0, linked: Int = 0, duplicate: Bool = false) -> MessageWorkCaptureNotice {
            MessageWorkCaptureNotice(receipt: WorkMessageCaptureReceipt(
                itemID: UUID(), addedMaterialCount: 1, referencedOnlyMaterialCount: linked,
                failedMaterialCount: failed, refusedMaterialCount: refused, wasAlreadyCaptured: duplicate
            ))
        }
        XCTAssertNotNil(notice().completedSaveID)
        XCTAssertNil(notice(duplicate: true).completedSaveID)
        XCTAssertNil(notice(failed: 1).completedSaveID)
        XCTAssertNil(notice(refused: 1).completedSaveID)
        XCTAssertNil(notice(linked: 1).completedSaveID)
    }
}
