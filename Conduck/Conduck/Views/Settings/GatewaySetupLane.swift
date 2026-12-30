// SPDX-License-Identifier: Apache-2.0

// Conduck
// GatewaySetupLane.swift
//
// Connection-guide presentation state shared by the Settings hosts.

import Foundation

/// One guided-flow presentation: destination + presence as a SINGLE value.
/// iOS/iPadOS bind this to `.fullScreenCover(item:)`, whose content closure is
/// handed THIS value — so the cover can never build against a destination that
/// hasn't committed yet. (A two-field shape — a Bool switch plus a separate
/// `initialPath` — races on iOS 26: the first present builds content before the
/// path write lands and opens the chooser instead of the deep-link; deferring
/// the switch-flip a runloop tick does not reliably close that race either.)
/// The fresh `id` per present also gives each open a fresh cover identity, so
/// step `@State` never leaks between runs.
struct GuidedGatewayPresentation: Identifiable {
    let id = UUID()
    /// Where the guided flow opens (`nil` == the chooser).
    let initialPath: GatewayPath?
}

/// Drives the guided-setup presentation from a window-root container. On macOS the
/// guided flow is a FULL-WINDOW overlay owned by `MainWindowView` (a `.sheet` is
/// always an inset panel and can't go edge-to-edge), threaded down through
/// `MacSettingsView` to `MacPersonalAICategory`; iOS/iPadOS use a
/// `.fullScreenCover(item:)` hosted at their settings NavigationStack root. Either
/// way the Personal AI screen only TRIGGERS the flow — it owns no hand-off state.
struct GuidedGatewayHostState {
    /// The active presentation — non-nil while the guided flow is showing.
    /// iOS/iPadOS hosts bind `$….presentation` as the cover item; macOS
    /// `if let`s it for the window overlay. Triggers go through
    /// `present(initialPath:)` / `dismiss()`, never field writes.
    var presentation: GuidedGatewayPresentation? = nil

    /// A manual editor to open when the guide hands control back to Settings.
    var manualTarget: RemoteAgentRef? = nil

    /// Whether the guided flow is showing. Read-only on purpose — presenting
    /// must go through `present(initialPath:)` so destination and presence
    /// commit as one value.
    var isPresented: Bool { presentation != nil }

    /// Open the guided flow at `initialPath` (`nil` == the chooser).
    mutating func present(initialPath: GatewayPath? = nil) {
        presentation = GuidedGatewayPresentation(initialPath: initialPath)
    }

    /// Close the guided flow.
    mutating func dismiss() { presentation = nil }
}
