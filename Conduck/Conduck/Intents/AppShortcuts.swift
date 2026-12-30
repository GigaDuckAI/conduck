// SPDX-License-Identifier: Apache-2.0

// Conduck
// AppShortcuts.swift
//

import AppIntents

/// App Shortcuts provider — makes intents automatically available in
/// Settings → Shortcuts so users can wire them to Action Button / Control
/// Center / Back Tap without writing a custom shortcut first.
struct ConduckShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        // Main capture-and-converse shortcut (Action Button / lock-screen widget).
        AppShortcut(
            intent: ConverseIntent(),
            phrases: [
                "Ask \(.applicationName)",                   // xcstrings
                "Talk to \(.applicationName)"                // xcstrings
            ],
            // Conduck-branded, not mascot-branded: this tile is user-visible in
            // the Shortcuts app, and the duck's name belongs to the character,
            // never to a product string. (The BUNDLED `GigaAction.shortcut`
            // file keeps its name — `shortcuts://run-shortcut?name=GigaAction`
            // addresses it by that name, so renaming the file is a separate,
            // contract-breaking change.)
            shortTitle: LocalizedStringResource("Ask Conduck", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),                        // xcstrings
            systemImageName: "mic.fill"
        )

        // Readiness pre-check — the default gateway AND the connection. It must
        // stay the FIRST action in the bundled shortcut: a check that runs after
        // `Record Audio` cannot save the recording it exists to protect, and the
        // whole point is to refuse before the microphone rather than after.
        AppShortcut(
            intent: CheckNetworkIntent(),
            phrases: [
                "Check \(.applicationName) is ready"          // xcstrings
            ],
            shortTitle: LocalizedStringResource("Check Conduck", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),                      // xcstrings
            systemImageName: "checkmark.shield"
        )

        // Fast, inert capture for Siri, the Action Button, and user-built
        // shortcuts. It appends one card to the Work desk; it never selects a
        // gateway or sends anything.
        AppShortcut(
            intent: CaptureWorkboardIntent(),
            phrases: [
                "Add a thought to my Work desk in \(.applicationName)",       // xcstrings
                "Capture a thought in \(.applicationName)"                     // xcstrings
            ],
            shortTitle: LocalizedStringResource("Add to Work", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),                        // xcstrings
            systemImageName: "tray.and.arrow.down.fill"
        )

        // The files half of the same lane. Phrases carry no platform name (an
        // App Intent that names one is rejected at upload) and no verb that
        // could read as sending — this action copies files onto the desk and
        // stops there.
        AppShortcut(
            intent: AddFilesToWorkIntent(),
            phrases: [
                "Add files to Work in \(.applicationName)",                    // xcstrings
                "Put this on my Work desk in \(.applicationName)"              // xcstrings
            ],
            shortTitle: LocalizedStringResource("Add Files to Work", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),                  // xcstrings
            systemImageName: "doc.badge.plus"
        )

        // The launcher for Work's voice capture. It opens the app on the desk
        // rather than recording headlessly: a recorder with no screen is one
        // nobody can stop.
        AppShortcut(
            intent: RecordWorkNoteIntent(),
            phrases: [
                "Record a note to Work in \(.applicationName)",                // xcstrings
                "Save a voice note to Work in \(.applicationName)"             // xcstrings
            ],
            shortTitle: LocalizedStringResource("Record a Note to Work", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),              // xcstrings
            systemImageName: "mic.badge.plus"
        )
        #if os(iOS)
        AppShortcut(
            intent: CoordinatorIntent(),
            phrases: ["Route my request with \(.applicationName)"],
            shortTitle: LocalizedStringResource("coordinator.voice.action", defaultValue: "Ask Coordinator", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
            systemImageName: "arrow.triangle.branch"
        )
        #endif
    }

    static var shortcutTileColor: ShortcutTileColor {
        .teal
    }
}
