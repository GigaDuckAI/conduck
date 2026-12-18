// SPDX-License-Identifier: Apache-2.0

// Verify the slow-connection hint actually gains room in a narrow thread.

#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import Conduck

@MainActor
final class PhotoUploadRenderTests: XCTestCase {
    func testStallGuidanceExpandsBelowMeasuredProgress() throws {
        let lastAdvance = Date()
        let upload = try XCTUnwrap(PhotoUploadPresentation(
            phase: .sending, progress: .init(sent: 370_000, expected: 1_000_000, lastProgressAt: lastAdvance)
        ))
        func render(after seconds: TimeInterval) throws -> UIImage {
            let renderer = ImageRenderer(content:
                PhotoUploadIndicator(
                    upload: upload, elapsed: 15 + seconds,
                    showsGuidance: upload.needsGuidance(at: lastAdvance.addingTimeInterval(seconds))
                )
                .frame(width: 254)
                .padding(14)
                .background(Color(white: 0.1))
                .environment(\.colorScheme, .dark)
            )
            renderer.scale = 3
            return try XCTUnwrap(renderer.uiImage)
        }
        let moving = try render(after: 1)
        let paused = try render(after: 40)
        XCTAssertEqual(paused.size.width, moving.size.width)
        XCTAssertGreaterThan(paused.size.height, moving.size.height)
        let image = XCTAttachment(data: try XCTUnwrap(paused.pngData()), uniformTypeIdentifier: "public.png")
        image.name = "Phone stalled upload"
        image.lifetime = .keepAlways
        add(image)
    }
}
#endif
