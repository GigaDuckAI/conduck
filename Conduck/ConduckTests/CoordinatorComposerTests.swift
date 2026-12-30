// SPDX-License-Identifier: Apache-2.0

// A failed Coordinator dictation must not become an ordinary Chat retry.
// Run the real queue against an isolated directory and stub only capture/STT.

import XCTest
@testable import Conduck

final class CoordinatorComposerTests: XCTestCase {
    @MainActor
    func testCoordinatorCannotQueueOrConsumeDirectChatRecordings() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("coordinator-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingRetryStore(containerURL: directory, defaults: InMemoryDefaultsStore())
        let ordinary = InAppAudioRecorder()
        let directAudio = Data(repeating: 0x7F, count: 4_096)
        ordinary.retryLaneForTesting = queue
        ordinary.capturedAudioForTesting = directAudio
        ordinary.transcriptionHopForTesting = { _ in .failure(.persistentNetworkFailure) }
        _ = await ordinary._finishCaptureForTesting()
        let saved = await queue.waitingCount()
        XCTAssertEqual(saved, 1, "The same error in direct Chat must still offer recovery")

        let recorder = InAppAudioRecorder(savesChatRetry: false)
        recorder.retryLaneForTesting = queue
        recorder.capturedAudioForTesting = Data(repeating: 0x55, count: 4_096)
        var scratch: URL?
        recorder.transcriptionHopForTesting = { url in
            scratch = url
            return .failure(.persistentNetworkFailure)
        }
        let failed = await recorder._finishCaptureForTesting()
        guard case .failure(.persistentNetworkFailure) = failed else { return XCTFail("Expected a visible error") }
        XCTAssertEqual(recorder.state, .error(.persistentNetworkFailure))
        for error in [AppError.persistentNetworkFailure, .sttProviderUnreachable, .sttServerError] {
            XCTAssertNotEqual(CoordinatorComposer.captureError(error), error.descriptionWithRecovery(),
                              "Direct Chat recovery promises the user a queued recording")
        }
        let temporaryRecording = try XCTUnwrap(scratch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryRecording.path))
        let afterFailure = await queue.waitingCount()
        XCTAssertEqual(afterFailure, 1)

        recorder.dismissError()
        recorder.transcriptionHopForTesting = { _ in .success("Read the server status") }
        let result = await recorder._finishCaptureForTesting()
        XCTAssertEqual(try result.get(), "Read the server status")
        let remaining = await queue.claimNext(surface: .chat)
        XCTAssertEqual(remaining?.entry.audioData, directAudio)
        let extra = await queue.waitingCount()
        XCTAssertEqual(extra, 0)
    }

    @MainActor
    func testLeavingDuringVoiceAuthorizationCannotStartAnInvisibleRecording() async {
        let recorder = InAppAudioRecorder(savesChatRetry: false)
        recorder.speechAuthorizationForTesting = .authorized
        var attempted = false
        recorder.microphoneStartForTesting = {
            attempted = true
            return true
        }
        let start = Task { @MainActor in await recorder.startRecording() }
        start.cancel()
        await start.value
        XCTAssertFalse(attempted)
        XCTAssertFalse(recorder.isActivelyRecording)
        XCTAssertEqual(recorder.state, .idle)
    }
}
