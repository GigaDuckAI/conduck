// SPDX-License-Identifier: Apache-2.0

// ConduckTests
// PendingRetryStoreNoRegressTests.swift
//
// Only unclaimed chat retries should be offered. These cases seed the old
// wire format directly because the current writer cannot create a private
// capture. Index rows, sidecars and filenames can survive independently.

import XCTest
@testable import Conduck

final class PendingRetryStoreNoRegressTests: XCTestCase {

    private var container: URL!
    private var defaults: InMemoryDefaultsStore!
    private var queue: PendingRetryStore!

    override func setUp() {
        super.setUp()
        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("pending-retry-no-regress-\(UUID().uuidString)", isDirectory: true)
        defaults = InMemoryDefaultsStore()
        queue = PendingRetryStore(containerURL: container, defaults: defaults)
    }

    override func tearDown() {
        if let container { try? FileManager.default.removeItem(at: container) }
        queue = nil
        defaults = nil
        container = nil
        super.tearDown()
    }

    /// A mixed index must not hide a valid chat recording or reinterpret an
    /// older private capture as a chat, regardless of timestamp or lease.
    func testMixedIndexOnlyOffersTheChatRecording() async throws {
        let chat = Self.metadata(id: UUID())
        let oldID = UUID()
        let old = Self.legacyCapture(oldID)
        let chatJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(chat))
        defaults.set(try JSONSerialization.data(withJSONObject: [old, chatJSON]),
                     forKey: PendingRetryDefaultsKeys.queue)
        // The transitional name does not say where this recording belongs.
        try Data("private".utf8).write(to: container.appendingPathComponent(
            PendingRetryFiles.transitionalAudio(oldID)
        ))
        try Self.recordingBytes.write(to: container.appendingPathComponent(
            PendingRetryFiles.audio(chat.id, .chat)
        ))

        let count = await queue.waitingCount()
        XCTAssertEqual(count, 1)
        let rejected = await queue.claim(id: oldID)
        XCTAssertNil(rejected)
        let claims = await queue.load()
        XCTAssertEqual(claims.map(\.metadata.id), [chat.id])
        let first = await queue.claimNext()
        let claim = try XCTUnwrap(first)
        XCTAssertEqual(claim.id, chat.id)
        XCTAssertEqual(claim.entry.audioData, Self.recordingBytes)
        _ = await queue.clear(claim)
        let next = await queue.claimNext()
        XCTAssertNil(next)
    }

    /// The app can be interrupted before the index is committed. A private
    /// filename must suffice even when there is no readable sidecar, and a
    /// private sidecar must suffice even when the filename is ambiguous.
    func testInterruptedPrivateCapturesAreNotAdoptedAsChat() async throws {
        let filenameOnly = UUID()
        let sidecarOnly = UUID()
        let oldAudio = container.appendingPathComponent("pending_retry_audio_work_\(filenameOnly.uuidString).m4a")
        let oldImage = container.appendingPathComponent("pending_retry_work_image_\(filenameOnly.uuidString).bin")
        let unlabeled = container.appendingPathComponent(PendingRetryFiles.transitionalAudio(sidecarOnly))
        try Data("private".utf8).write(to: oldAudio)
        try Data("private".utf8).write(to: oldImage)
        try Data("private".utf8).write(to: unlabeled)
        try JSONSerialization.data(withJSONObject: ["metadata": Self.legacyCapture(sidecarOnly)])
            .write(to: container.appendingPathComponent(PendingRetryFiles.sidecar(sidecarOnly)))

        await queue.cleanupExpired()
        let count = await queue.pendingCount()
        let claim = await queue.claimNext()
        let loaded = await queue.load()
        let reads = await queue.audioReadsForTesting
        XCTAssertEqual(count, 0)
        XCTAssertNil(claim)
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertEqual(reads, 0)
        for file in [oldAudio, oldImage, unlabeled] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }

        await queue.clear()
        for file in [oldAudio, oldImage, unlabeled] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testPrivateSidecarOverridesStaleChatIndex() async throws {
        let id = UUID()
        let row = Self.metadata(id: id)
        try await queue.save(audioData: Self.recordingBytes, metadata: row)
        try JSONSerialization.data(withJSONObject: ["metadata": Self.legacyCapture(id)])
            .write(to: container.appendingPathComponent(PendingRetryFiles.sidecar(id)))

        let count = await queue.pendingCount()
        let claim = await queue.claim(id: id)
        let next = await queue.claimNext()
        XCTAssertEqual(count, 0)
        XCTAssertNil(claim)
        XCTAssertNil(next)
    }

    func testExpiredPrivateCaptureSweepsOnlyItsOwnRetryFiles() async throws {
        let old = UUID()
        let recorded = Self.legacyCapture(old, created: Self.expired)
        let chat = Self.metadata(id: UUID())
        try await queue.save(audioData: Self.recordingBytes, metadata: chat)
        let chatJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(chat))
        defaults.set(try JSONSerialization.data(withJSONObject: [recorded, chatJSON]),
                     forKey: PendingRetryDefaultsKeys.queue)
        let payloads = [PendingRetryFiles.audio(old, .retired), PendingRetryFiles.retiredImage(old),
                        PendingRetryFiles.transitionalAudio(old)]
        for file in payloads {
            try Data("private".utf8).write(to: container.appendingPathComponent(file))
        }
        try JSONSerialization.data(withJSONObject: ["metadata": recorded])
            .write(to: container.appendingPathComponent(PendingRetryFiles.sidecar(old)))
        let unrelated = container.appendingPathComponent("material_\(old.uuidString).bin")
        try Data("untouched".utf8).write(to: unrelated)

        await queue.cleanupExpired()

        for file in payloads + [PendingRetryFiles.sidecar(old), PendingRetryFiles.tombstone(old)] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: container.appendingPathComponent(file).path))
        }
        let index = try XCTUnwrap(defaults.data(forKey: PendingRetryDefaultsKeys.queue))
        XCTAssertEqual(try JSONDecoder().decode([PendingRetryMetadata].self, from: index).map(\.id), [chat.id])
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("untouched".utf8))
        let offered = await queue.claimNext()
        XCTAssertEqual(offered?.id, chat.id)
        XCTAssertEqual(offered?.entry.audioData, Self.recordingBytes)
    }

    func testOrphanedPrivateAudioAndImageExpireByFileAge() async throws {
        let first = UUID()
        let second = UUID()
        let stale = [PendingRetryFiles.audio(first, .retired), PendingRetryFiles.sidecar(first),
                     PendingRetryFiles.retiredImage(second)]
        for file in stale {
            let url = container.appendingPathComponent(file)
            try Data("partial".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Self.expired], ofItemAtPath: url.path)
        }

        await queue.cleanupExpired()

        for file in stale {
            XCTAssertFalse(FileManager.default.fileExists(atPath: container.appendingPathComponent(file).path))
        }
        let claim = await queue.claimNext()
        XCTAssertNil(claim)
    }

    /// The queue index may already have been rewritten without this ID when
    /// a deletion is interrupted. Even a remaining chat-named file cannot
    /// re-enter the queue while cleanup is blocked.
    func testFailedPurgeKeepsSuppressionUntilAllPayloadsAreGone() async throws {
        let id = UUID()
        let retired = Self.legacyCapture(id, created: Self.expired)
        defaults.set(try JSONSerialization.data(withJSONObject: [retired]), forKey: PendingRetryDefaultsKeys.queue)
        let audio = container.appendingPathComponent(PendingRetryFiles.audio(id, .chat))
        try Data("private".utf8).write(to: audio)
        let obstruction = container.appendingPathComponent(PendingRetryFiles.transitionalAudio(id))
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: false)
        let marker = container.appendingPathComponent(PendingRetryFiles.tombstone(id))

        await queue.cleanupExpired()
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        let restarted = PendingRetryStore(containerURL: container, defaults: defaults)
        let claim = await restarted.claimNext()
        XCTAssertNil(claim)
        XCTAssertTrue(FileManager.default.fileExists(atPath: obstruction.path))
        try FileManager.default.removeItem(at: obstruction)

        await restarted.cleanupExpired()
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let reoffered = await restarted.claimNext()
        XCTAssertNil(reoffered)
    }

    private static var expired: Date {
        Date().addingTimeInterval(-PendingRetryMetadata.transcriptionRetryTTL - 60)
    }

    // MARK: - What a person is waiting on

    func testWaitingCountSkipsACaptureItsOwnLaneIsHolding() async throws {
        try await queue.save(
            audioData: Self.recordingBytes,
            metadata: Self.metadata(id: UUID())
        )
        let claimed = await queue.claimNext()
        let claim = try XCTUnwrap(claimed)

        let waiting = await queue.waitingCount()
        let pending = await queue.pendingCount()

        XCTAssertEqual(
            waiting, 0,
            """
            MEASURED: nothing is waiting for a person while its own lane is transcribing it. \
            On `pendingCount()` the retry row flashes through every successful recording.
            """
        )
        XCTAssertEqual(pending, 1, "the capture IS queued; the two questions are different")
        let hasWaitingWhileHeld = await queue.hasWaiting()
        XCTAssertFalse(hasWaitingWhileHeld)
        await queue.release(claim)
        let afterHandBack = await queue.waitingCount()
        XCTAssertEqual(
            afterHandBack, 1,
            "a lane that gives the capture back has made it somebody's to finish again"
        )
        let hasWaitingAfterHandBack = await queue.hasWaiting()
        XCTAssertTrue(hasWaitingAfterHandBack)
    }

    func testWaitingCountReturnsEveryCaptureNobodyIsHolding() async throws {
        for _ in 0..<3 {
            try await queue.save(
                audioData: Self.recordingBytes,
                metadata: Self.metadata(id: UUID())
            )
        }
        let held = await queue.claimNext()
        XCTAssertNotNil(held, "the fixture must actually reserve one")

        let waiting = await queue.waitingCount()

        XCTAssertEqual(waiting, 2, "one is held; the two behind it are waiting")
    }

    private static let recordingBytes = Data("chat".utf8)

    private static func metadata(id: UUID) -> PendingRetryMetadata {
        PendingRetryMetadata(
            id: id, createdAt: Date(),
            audioFileURL: URL(fileURLWithPath: "/dev/null"),
            preferredLanguage: nil, attemptCount: 1, lastErrorCode: nil,
            destination: .chat
        )
    }

    private static func legacyCapture(_ id: UUID, created: Date = Date()) -> [String: Any] {
        [
            "id": id.uuidString,
            "createdAt": created.timeIntervalSinceReferenceDate,
            "audioFileURL": "file:///dev/null",
            "attemptCount": 1,
            "destination": "work",
            "transcript": "private",
            "publicationState": "phaseOneFailed"
        ]
    }
}
