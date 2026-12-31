// SPDX-License-Identifier: Apache-2.0

// The macOS region picker must stop a cancelled capture before it starts a
// microphone or stages pixels. These cross-file guards run in the iOS suite.

import XCTest

final class RegionCaptureOutcomeGuardTests: XCTestCase {
    private static let capturePath = "Conduck/ScreenCapture/RegionCaptureController.swift"

    func testCancellingCaptureDoesNotStageAnImageOrStartVoice() throws {
        let picker = try RefusalLaneSource.source(at: Self.capturePath)
        let keyboard = try RefusalLaneSource.body(ofFunction: "keyDown", in: picker, path: Self.capturePath)
        XCTAssertTrue(keyboard.contains("event.keyCode == 53"))
        XCTAssertTrue(keyboard.contains("onCancel?()"))
        XCTAssertTrue(picker.contains("guard let selection = await presentOverlay() else { return nil }"))

        let path = "Conduck/MenuBar/MenuBarController.swift"
        let controller = try RefusalLaneSource.source(at: path)
        let handler = try RefusalLaneSource.body(ofFunction: "handleRegionCapturePress", in: controller, path: path)
        let capture = try XCTUnwrap(handler.range(of:
            "guard let data = await regionCapture.captureRegion(requiresMicrophone: !textMode) else { return }"
        ))
        let staging = try XCTUnwrap(handler.range(of: "coordinator.setPendingCaptureImage("))
        XCTAssertLessThan(capture.upperBound, staging.lowerBound)
    }

    func testSecondPressCannotStackAnotherPickerDuringPermissionAlert() throws {
        let source = try RefusalLaneSource.source(at: Self.capturePath)
        let flow = try RefusalLaneSource.body(ofFunction: "captureRegion", in: source, path: Self.capturePath)
        let lock = try XCTUnwrap(flow.range(of: "guard !captureFlowActive else { return nil }"))
        let unlock = try XCTUnwrap(flow.range(of: "defer { captureFlowActive = false }"))
        let request = try XCTUnwrap(flow.range(of: "await preflightPermissions("))
        XCTAssertLessThan(lock.upperBound, unlock.lowerBound)
        XCTAssertLessThan(unlock.upperBound, request.lowerBound)
    }
}
