// SPDX-License-Identifier: Apache-2.0

// Verify the local review budget against fixed instants and isolated defaults,
// including the original format that did not distinguish manual handoffs.

import XCTest
@testable import Conduck

@MainActor
final class AppReviewUsageTests: XCTestCase {
    private let key = "appReview.usage.v1"
    private let start = Date(timeIntervalSince1970: 1_800_057_600) // UTC midnight.
    private func date(_ day: Double) -> Date { start.addingTimeInterval(day * 86_400) }

    private func recordDays(_ days: ClosedRange<Int>, in usage: AppReviewUsage) {
        for day in days { usage.recordActiveDay(now: date(Double(day))) }
    }

    private func storedState(_ defaults: InMemoryDefaultsStore) throws -> [String: Any] {
        let data = try XCTUnwrap(defaults.data(forKey: key))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testThirdDistinctDayQualifiesWithoutOtherUsageRequirements() {
        let usage = AppReviewUsage(dependencies: .inMemory())
        XCTAssertFalse(usage.isEligible)
        XCTAssertFalse(usage.claimRequest(now: date(0)))
        usage.recordActiveDay(now: date(0))
        XCTAssertFalse(usage.isEligible(now: date(0)))
        usage.recordActiveDay(now: date(1))
        XCTAssertFalse(usage.isEligible(now: date(1)))
        usage.recordActiveDay(now: date(2))
        XCTAssertTrue(usage.isEligible(now: date(2)))
        XCTAssertTrue(usage.claimRequest(now: date(2)))
    }

    func testRepeatedForegroundEventsOnSameDayCountOnlyOnce() throws {
        let defaults = InMemoryDefaultsStore()
        let usage = AppReviewUsage(dependencies: .inMemory(defaults: defaults))
        for hour in 0..<24 { usage.recordActiveDay(now: date(0).addingTimeInterval(Double(hour * 3_600))) }
        XCTAssertFalse(usage.isEligible(now: date(1)))
        XCTAssertEqual(try storedState(defaults)["activeDayCount"] as? Int, 1)
        usage.recordActiveDay(now: date(1))
        XCTAssertFalse(usage.isEligible(now: date(1)))
        usage.recordActiveDay(now: date(2))
        XCTAssertTrue(usage.isEligible(now: date(2)))
    }

    func testLongGapsCountObservedDaysRatherThanElapsedDays() {
        let usage = AppReviewUsage(dependencies: .inMemory())
        usage.recordActiveDay(now: date(0))
        usage.recordActiveDay(now: date(100))
        XCTAssertFalse(usage.isEligible(now: date(100)))
        usage.recordActiveDay(now: date(1_000))
        XCTAssertTrue(usage.isEligible(now: date(1_000)))
    }

    func testClockRollbackDoesNotAdvanceTheCounter() throws {
        let defaults = InMemoryDefaultsStore()
        let usage = AppReviewUsage(dependencies: .inMemory(defaults: defaults))
        usage.recordActiveDay(now: date(10))
        usage.recordActiveDay(now: date(11))
        for day in [0.0, 1, 10, 11] { usage.recordActiveDay(now: date(day)) }
        XCTAssertFalse(usage.isEligible(now: date(11)))
        XCTAssertEqual(try storedState(defaults)["activeDayCount"] as? Int, 2)
        usage.recordActiveDay(now: date(12))
        XCTAssertFalse(usage.claimRequest(now: date(11)))
        XCTAssertTrue(usage.isEligible(now: date(12)))
    }

    func testCounterStaysCappedWhenPresentationIsDeferred() throws {
        let defaults = InMemoryDefaultsStore()
        let usage = AppReviewUsage(dependencies: .inMemory(defaults: defaults))
        recordDays(0...99, in: usage)
        XCTAssertTrue(usage.isEligible(now: date(99)))
        XCTAssertEqual(try storedState(defaults)["activeDayCount"] as? Int, 3)
    }

    func testRelaunchPreservesDayCountWithoutCountingSameDayAgain() {
        let dependencies = SettingsDependencies.inMemory()
        let first = AppReviewUsage(dependencies: dependencies)
        first.recordActiveDay(now: date(0))
        first.recordActiveDay(now: date(1))
        let relaunched = AppReviewUsage(dependencies: dependencies)
        relaunched.recordActiveDay(now: date(1))
        XCTAssertFalse(relaunched.isEligible(now: date(1)))
        relaunched.recordActiveDay(now: date(2))
        XCTAssertTrue(relaunched.isEligible(now: date(2)))
    }

    func testSecondClaimRequiresFullIntervalAndRetiresAcrossWindowsAndRelaunches() throws {
        let defaults = InMemoryDefaultsStore()
        let dependencies = SettingsDependencies.inMemory(defaults: defaults)
        let usage = AppReviewUsage(dependencies: dependencies)
        let otherWindow = AppReviewUsage(dependencies: dependencies)
        recordDays(0...2, in: usage)
        XCTAssertTrue(otherWindow.isEligible(now: date(2.5)))
        XCTAssertTrue(usage.claimRequest(now: date(2.5)))
        // The original app reads this bit even on downgrade.
        XCTAssertEqual(try storedState(defaults)["hasRequested"] as? Bool, true)
        XCTAssertFalse(otherWindow.claimRequest(now: date(2.5)))
        recordDays(3...13, in: otherWindow)
        let relaunched = AppReviewUsage(dependencies: dependencies)
        let boundary = date(122.5)
        relaunched.recordActiveDay(now: date(122))
        XCTAssertFalse(relaunched.isEligible(now: boundary.addingTimeInterval(-1)))
        XCTAssertFalse(relaunched.claimRequest(now: boundary.addingTimeInterval(-1)))
        XCTAssertTrue(relaunched.isEligible(now: boundary))
        XCTAssertTrue(relaunched.claimRequest(now: boundary))
        XCTAssertFalse(otherWindow.claimRequest(now: boundary))
        XCTAssertEqual(try storedState(defaults)["hasRequested"] as? Bool, true)
        let later = AppReviewUsage(dependencies: dependencies)
        recordDays(300...320, in: later)
        XCTAssertFalse(later.isEligible(now: date(320)))
        XCTAssertFalse(later.claimRequest(now: date(320)))
    }

    func testTenNewDaysExcludeDaysBeforeFirstRequestItsOwnDayAndClockRollback() {
        let usage = AppReviewUsage(dependencies: .inMemory())
        recordDays(0...20, in: usage)
        // The foreground interval crosses midnight before the first claim.
        XCTAssertTrue(usage.claimRequest(now: date(21)))
        usage.recordActiveDay(now: date(21.5))
        recordDays(22...29, in: usage)
        recordDays(24...29, in: usage)
        usage.recordActiveDay(now: date(200))
        XCTAssertFalse(usage.isEligible(now: date(200)))
        XCTAssertFalse(usage.claimRequest(now: date(200)))
        usage.recordActiveDay(now: date(201))
        XCTAssertTrue(usage.claimRequest(now: date(201)))
    }

    func testManualReviewHandoffRetiresRequestsAtAnyStage() {
        for stage in [0, 1, 2, 3] {
            let dependencies = SettingsDependencies.inMemory()
            let usage = AppReviewUsage(dependencies: dependencies)
            if stage >= 1 { recordDays(0...2, in: usage) }
            if stage >= 2 { XCTAssertTrue(usage.claimRequest(now: date(2))) }
            if stage == 3 {
                recordDays(113...122, in: usage)
                XCTAssertTrue(usage.isEligible(now: date(122)))
            }
            usage.suppressRequests()
            usage.suppressRequests()
            let relaunched = AppReviewUsage(dependencies: dependencies)
            recordDays(300...320, in: relaunched)
            XCTAssertFalse(relaunched.isEligible(now: date(320)))
            XCTAssertFalse(relaunched.claimRequest(now: date(320)))
        }
    }

    func testLegacyManualAndAutomaticClaimsStayRetired() {
        let oldRecords = [
            #"{"activeDayCount":0,"hasRequested":true}"#,
            #"{"lastActiveDay":12,"activeDayCount":3,"hasRequested":true}"#
        ]
        for record in oldRecords {
            let defaults = InMemoryDefaultsStore(seed: [key: Data(record.utf8)])
            let usage = AppReviewUsage(dependencies: .inMemory(defaults: defaults))
            recordDays(0...15, in: usage)
            XCTAssertFalse(usage.isEligible(now: date(300)))
            XCTAssertFalse(usage.claimRequest(now: date(300)))
        }
    }

    func testLegacyUnclaimedDaysCountTowardFirstRequest() {
        let old = Data(#"{"lastActiveDay":12,"activeDayCount":2,"hasRequested":false}"#.utf8)
        let defaults = InMemoryDefaultsStore(seed: [key: old])
        let usage = AppReviewUsage(dependencies: .inMemory(defaults: defaults))
        usage.recordActiveDay(now: date(0))
        XCTAssertTrue(usage.claimRequest(now: date(0)))
        recordDays(1...10, in: usage)
        XCTAssertTrue(usage.claimRequest(now: date(120)))
    }

    func testInvalidDatesNeverCreateAnActiveDayOrConsumeAClaim() {
        let defaults = InMemoryDefaultsStore()
        let usage = AppReviewUsage(dependencies: .inMemory(defaults: defaults))
        let invalid = [Double.nan, Double.infinity, -1].map { Date(timeIntervalSince1970: $0) }
        for date in invalid { usage.recordActiveDay(now: date) }
        XCTAssertNil(defaults.object(forKey: key))
        recordDays(0...2, in: usage)
        for date in invalid { XCTAssertFalse(usage.claimRequest(now: date)) }
        XCTAssertTrue(usage.claimRequest(now: date(2)))
    }

    func testMalformedStateFailsClosedAndCannotBeResetByMoreActiveDays() {
        let invalid: [Any] = [
            "wrong storage type", Data("not JSON".utf8),
            Data(#"{"activeDayCount":3,"hasRequested":false}"#.utf8),
            Data(#"{"lastActiveDay":12,"activeDayCount":4,"hasRequested":false}"#.utf8),
            Data(#"{"lastActiveDay":-1,"activeDayCount":3,"hasRequested":false}"#.utf8),
            Data(#"{"lastActiveDay":12,"activeDayCount":0,"hasRequested":false}"#.utf8),
            Data(#"{"lastActiveDay":12,"activeDayCount":3}"#.utf8),
            Data(#"{"lastActiveDay":12000,"activeDayCount":3,"hasRequested":false,"followUp":{"firstRequestAt":0,"newActiveDays":10}}"#.utf8),
            Data(#"{"lastActiveDay":12000,"activeDayCount":3,"hasRequested":true,"followUp":{"firstRequestAt":0,"newActiveDays":11}}"#.utf8),
            Data(#"{"lastActiveDay":12,"activeDayCount":3,"hasRequested":true,"followUp":{"firstRequestAt":0,"newActiveDays":10}}"#.utf8)
        ]
        for raw in invalid {
            let defaults = InMemoryDefaultsStore(seed: [key: raw])
            let usage = AppReviewUsage(dependencies: .inMemory(defaults: defaults))
            recordDays(0...15, in: usage)
            XCTAssertFalse(usage.isEligible(now: date(300)))
            XCTAssertFalse(usage.claimRequest(now: date(300)))
        }
    }

    func testStateNeverWritesToCloud() {
        let cloud = InMemoryUbiquitousStore()
        let usage = AppReviewUsage(dependencies: .inMemory(ubiquitous: cloud, cloudAvailable: true))
        recordDays(0...2, in: usage)
        XCTAssertTrue(usage.claimRequest(now: date(2)))
        recordDays(3...12, in: usage)
        XCTAssertTrue(usage.claimRequest(now: date(122)))
        usage.suppressRequests()
        XCTAssertTrue(cloud.dictionaryRepresentation().isEmpty)
        XCTAssertEqual(cloud.synchronizeCallCount, 0)
    }

    func testClearingUsageHistoryCannotRearmAClaimOrManualHandoff() async {
        for manual in [false, true] {
            let dependencies = SettingsDependencies.inMemory()
            let usage = AppReviewUsage(dependencies: dependencies)
            recordDays(0...2, in: usage)
            if manual {
                usage.suppressRequests()
            } else {
                XCTAssertTrue(usage.claimRequest(now: date(2)))
                recordDays(3...12, in: usage)
                XCTAssertTrue(usage.claimRequest(now: date(122)))
            }
            let settings = SettingsManager(dependencies: dependencies)
            await settings.advanceGatewayUsageClearedThrough(date(150))
            let relaunched = AppReviewUsage(dependencies: dependencies)
            recordDays(300...320, in: relaunched)
            XCTAssertFalse(relaunched.isEligible(now: date(320)))
            XCTAssertFalse(relaunched.claimRequest(now: date(320)))
        }
    }
}
