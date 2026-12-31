// SPDX-License-Identifier: Apache-2.0

// Direct dictation shares a cancellable transcription task with Coordinator.
// Once cancelled, neither a late answer nor a retryable failure should produce
// a draft or leave a recording for later delivery.

import XCTest
@testable import Conduck

@MainActor
final class InAppAudioRecorderTests: XCTestCase {
    func testCancelDiscardsBothLateTextAndLateRetryableErrors() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cancelled-dictation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingRetryStore(containerURL: directory, defaults: InMemoryDefaultsStore())
        let recorder = InAppAudioRecorder()
        recorder.retryLaneForTesting = queue
        recorder.capturedAudioForTesting = Data(repeating: 0x7F, count: 4_096)

        let lateResults: [Result<String, AppError>] = [
            .success("A late answer"),
            .failure(.persistentNetworkFailure)
        ]
        for result in lateResults {
            var scratch: URL?
            recorder.transcriptionHopForTesting = { [weak recorder] url in
                scratch = url
                recorder?.cancelProcessing()
                return result
            }

            let outcome = await recorder._finishCaptureForTesting()
            guard case .failure(.unknown(let error)) = outcome, error is CancellationError else {
                return XCTFail("Cancelled dictation must discard the provider's answer.")
            }
            XCTAssertEqual(recorder.state, .idle)
            let recording = try XCTUnwrap(scratch)
            XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path))
            let waiting = await queue.waitingCount()
            XCTAssertEqual(waiting, 0)
        }
    }
}
