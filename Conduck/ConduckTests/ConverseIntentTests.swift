// SPDX-License-Identifier: Apache-2.0

// A saved shortcut can request an obsolete private destination. Verify that
// the actual intent refuses it before even validating the supplied recording.
// Keep the original phrases available to installed shortcuts and Siri.

import AppIntents
import XCTest
@testable import Conduck

@MainActor
final class ConverseIntentTests: XCTestCase {
    func testPrivateDestinationIsRefusedBeforeReadingTheRecording() async throws {
        let intent = ConverseIntent()
        intent.destination = try XCTUnwrap(GigaActionDestination(rawValue: "work"))
        intent.audioFile = IntentFile(data: Data(), filename: "empty.m4a")
        do {
            _ = try await intent.perform()
            XCTFail("An obsolete private action must never dispatch.")
        } catch AppError.invalidRequest(let message) {
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testShortcutPhrasesKeepExistingInvocationsAndAvoidPlatformNames() throws {
        let source = try RefusalLaneSource.source(at: "Conduck/Intents/AppShortcuts.swift")
        let phrases = source.split(separator: "\n").filter { $0.contains("\\(.applicationName)") }
        for phrase in [
            "Ask \\(.applicationName)",
            "Talk to \\(.applicationName)",
            "Check \\(.applicationName) is ready",
            "Route my request with \\(.applicationName)"
        ] {
            XCTAssertTrue(source.contains("\"\(phrase)\""), "Missing Siri phrase \(phrase)")
        }

        // A platform name in an App Shortcut can block App Store processing.
        let platformNames: Set<String> = [
            "iphone", "iphones", "ipad", "ipads", "ipados", "ios",
            "mac", "macs", "macos", "watch", "watches", "watchos", "carplay"
        ]
        for phrase in phrases {
            let words = phrase.lowercased().split { !$0.isLetter }.map(String.init)
            XCTAssertTrue(platformNames.isDisjoint(with: words), "Platform in Siri phrase \(phrase)")
        }
    }
}
