// SPDX-License-Identifier: Apache-2.0

// ConduckTests
// PendingRetryDiagnosticFactsTests.swift
//
// Support reports reduce the queue to anonymous counts. These deterministic
// cases preserve expiry and lease policies while proving
// that capture content, identity and timestamps never enter the report.

import XCTest
@testable import Conduck

final class PendingRetryDiagnosticFactsTests: XCTestCase {
    private typealias Capture = PendingRetryDiagnosticSnapshot.Capture
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testAnActiveLeaseIsProcessingAndExemptFromExpiry() {
        let expiredChat = metadata(at: now.addingTimeInterval(-700))
        let snapshot = PendingRetryDiagnosticSnapshot(captures: [
            Capture(metadata: expiredChat, isActivelyLeased: true)
        ], now: now)

        XCTAssertEqual(snapshot.totalCount, 1)
        XCTAssertEqual(snapshot.processingCount, 1)
        XCTAssertEqual(snapshot.availableCount, 0)

        let afterRelease = PendingRetryDiagnosticSnapshot(captures: [
            Capture(metadata: expiredChat)
        ], now: now)
        XCTAssertEqual(afterRelease.totalCount, 0, "the same expired capture is no longer protected after its lease ends")
    }

    func testBacklogCountsOnlyAvailableCaptures() {
        let snapshot = PendingRetryDiagnosticSnapshot(captures: [
            Capture(metadata: metadata(at: now)),
            Capture(metadata: metadata(at: now.addingTimeInterval(-700))),
            Capture(metadata: metadata(at: now.addingTimeInterval(-300))),
            Capture(metadata: metadata(at: now.addingTimeInterval(-500)), isActivelyLeased: true)
        ], now: now)

        XCTAssertEqual(snapshot.totalCount, 3)
        XCTAssertEqual(snapshot.availableCount, 2)
        XCTAssertEqual(snapshot.processingCount, 1)
    }

    func testMissingAudioAndUnreadableMetadataAreNeverOfferedAsAvailable() {
        let snapshot = PendingRetryDiagnosticSnapshot(captures: [
            Capture(metadata: metadata(at: now), audioFileExists: false),
            Capture(metadata: metadata(at: now), leaseStateKnown: false)
        ], now: now)

        XCTAssertEqual(snapshot.totalCount, 2)
        XCTAssertEqual(snapshot.missingAudioCount, 1)
        XCTAssertEqual(snapshot.accessUnavailableCount, 1)
        XCTAssertEqual(snapshot.processingCount, 0, "unreadable metadata is not evidence somebody is working")
        XCTAssertEqual(snapshot.availableCount, 0)
    }

    func testReportContainsOnlyReducedQueueFacts() {
        let capture = PendingRetryMetadata(
            id: UUID(), createdAt: now,
            audioFileURL: URL(fileURLWithPath: "/private/sensitive-recording.m4a"),
            preferredLanguage: "private-language", attemptCount: 1, lastErrorCode: 12345
        )
        let snapshot = PendingRetryDiagnosticSnapshot(
            captures: [Capture(metadata: capture)], now: now
        )

        XCTAssertEqual(snapshot.reportFact, "queued(total 1, available 1, processing 0, missing-audio 0, unreadable 0)")
        for secret in [capture.id.uuidString, "private", "12345", String(now.timeIntervalSince1970)] {
            XCTAssertFalse(snapshot.reportFact.contains(secret))
        }
    }

    private func metadata(at createdAt: Date) -> PendingRetryMetadata {
        PendingRetryMetadata(
            id: UUID(), createdAt: createdAt, audioFileURL: URL(fileURLWithPath: "/dev/null"),
            preferredLanguage: nil, attemptCount: 1, lastErrorCode: nil
        )
    }
}
