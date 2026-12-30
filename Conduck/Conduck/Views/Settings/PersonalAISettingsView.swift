// SPDX-License-Identifier: Apache-2.0

// Conduck
// PersonalAISettingsView.swift
//
// iOS / iPadOS Personal AI manages saved connections together. The
// standalone default selector only offers destinations that can send.
// Connections with incomplete local credentials stay reachable for repair.
//
// (The global Startup / Session landing-UX pickers now live on the ROOT
//  Settings page — `SettingsView` — directly below the "AI & Voice" section.)
//
// Per-gateway config (URL / token / cert / Test / Forget) lives in
// `RemoteAgentConfigBody` (PURE CONFIG, no in-detail Set-as-Default), pushed via
// `RemoteAgentDetailView`. macOS is `MacPersonalAICategory` (same model). One
// `navigationDestination` keyed on `PersonalAIRoute` serves both the chooser and
// the config detail.

#if os(iOS)
import SwiftUI

/// A typed navigation route for the Personal AI screen: the "Default for new
/// chats" chooser, or a per-gateway config detail. One `navigationDestination`
/// keyed on this so the selector and the gateway rows share one stack (mirrors
/// the Voice screen's `VoiceRoute`).
private enum PersonalAIRoute: Hashable {
    case defaultChooser
    case configure(RemoteAgentRef)
}

struct PersonalAISettingsView: View {
    @Bindable var viewModel: SettingsViewModel

    /// Drives all pushes (the default chooser + a gateway config detail).
    @State private var route: PersonalAIRoute?

    /// The guided-setup presentation is HOISTED to the settings container
    /// (`SettingsView` on iPhone, `IpadSettingsView` on iPad), which attaches the
    /// `.fullScreenCover` to its NavigationStack ROOT. A cover attached to THIS
    /// view never presents on iOS 26: this view is a pushed `navigationDestination`
    /// inside the Settings sheet, and iOS silently drops a full-screen cover
    /// presented from a pushed destination (the working `showSetupGuide` cover in
    /// `SettingsView` is attached to the stack root — that's the contrast that
    /// proves it). We OWN only the trigger (`isPresented`). This mirrors the macOS
    /// `MacPersonalAICategory` ⇄ `GuidedGatewayHostState` wiring.
    @Binding var guidedHost: GuidedGatewayHostState

    var body: some View {
        Form {
            if viewModel.hasLoadedRemoteAgentState {
                PersonalAIConnections(viewModel: viewModel, onAdd: { guidedHost.present() }) {
                    route = .configure($0)
                }
                defaultSelectorSection
                StreamRepliesSettingsSection(rows: viewModel.savedConnectionRows)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .navigationTitle(Text(LocalizedStringResource(
            "settings.remoteAgent.section.title",
            defaultValue: "Personal AI"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
        .navigationBarTitleDisplayMode(.inline)
        // A manual choice returns from the root cover to this stack.
        .onChange(of: guidedHost.manualTarget, initial: true) { _, target in
            guard let target else { return }
            guidedHost.manualTarget = nil
            route = .configure(target)
        }
        .navigationDestination(item: $route) { route in
            switch route {
            case .defaultChooser:
                DefaultGatewayPicker(
                    rows: viewModel.savedConnectionRows,
                    // `viewModel.setDefaultRemoteAgentRef` routes through
                    // `SettingsManager.applyUserChosenDefault` — the canonical
                    // user-choice writer, which also retires the sticky last-used
                    // pointer and acknowledges any pending adoption notice. Never
                    // call `SettingsManager.setDefaultRemoteAgentRef` from here.
                    onActivate: { ref in
                        Task {
                            await viewModel.setDefaultRemoteAgentRef(ref)
                            self.route = nil
                        }
                    },
                    defaultUnavailableName: viewModel.defaultSelectorUnavailableName,
                    needsDefaultChoice: viewModel.defaultSelectorNeedsChoice
                )
            case .configure(let ref):
                RemoteAgentDetailView(viewModel: viewModel, ref: ref, guidedHost: $guidedHost)
            }
        }
    }

    // MARK: - Default selector (the single "which gateway" surface)

    /// The "Default for new chats → <gateway>" selector — the one canonical
    /// place to choose the gateway new conversations start on (mirrors the Voice
    /// STT/TTS selectors). Tapping opens the chooser; the gateway rows below are
    /// configure-only.
    @ViewBuilder
    private var defaultSelectorSection: some View {
        // Two spellings of ONE section rather than a footer that renders an empty
        // view: an empty footer slot still occupies a position and would leave a
        // gap under the card. Everything but the footer is shared.
        if let footer = defaultSelectorFooter {
            Section {
                defaultSelectorRow
                if let missing = viewModel.missingDefaultPreset {
                    MissingDefaultAction(name: viewModel.displayName(for: missing)) {
                        route = .configure(missing)
                    }
                }
                coordinatorEntry
            } header: {
                defaultSelectorHeader
            } footer: {
                Text(footer)
            }
        } else {
            Section {
                defaultSelectorRow
                coordinatorEntry
            } header: {
                defaultSelectorHeader
            }
        }
    }

    private var coordinatorEntry: some View {
        CoordinatorSettingsEntry { route = .configure(.builtin(.openrouter)) }
    }

    private var defaultSelectorRow: some View {
        Button {
            route = .defaultChooser
        } label: {
            DefaultGatewaySelectorRow(
                // "Not chosen yet" rather than a name when no default is stored:
                // the compatibility shim projects to the built-in fallback there,
                // which may itself be configured, so a name would claim a choice
                // the user never made. Expressed through its OWN flag because
                // `defaultSelectorNeedsSetup` must stay byte-identical.
                defaultName: DefaultGatewayNotice.selectorValue(
                    needsChoice: viewModel.defaultSelectorNeedsChoice,
                    displayName: viewModel.defaultSelectorDisplayName
                )
            )
        }
        .buttonStyle(.plain)
    }

    // The tip sits in the HEADER, not the row: the row is a full-width
    // Button whose `contentShape` claims every point in it, and
    // `InfoTipButton`'s placement contract forbids nesting a tip inside a
    // row action (its taps would go to the row). Its trailing slot is
    // taken by the amber value + chevron, so the header is the one spot
    // that keeps the tip a separate, actionable sibling.
    private var defaultSelectorHeader: some View {
        HStack(spacing: 0) {
            Text(LocalizedStringResource(
                "settings.personalAI.newChats.header",
                defaultValue: "New chats use"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            InfoTipButton(tip: GatewayFieldTips.defaultForNewChats)
        }
    }

    /// The footer under the selector, or nil when the default is unremarkable.
    /// Unavailable-and-named first — the more specific fact — then the
    /// nothing-chosen state.
    ///
    /// This screen MAY name the gateway: the user opened Personal AI, which is
    /// asking. It may not call it a chore — "isn't available" rather than "isn't
    /// set up", and no "finish setting it up", because the storage cannot tell a
    /// key still crossing iCloud from a configuration abandoned long ago, and
    /// only one of those has anything to finish.
    ///
    /// Two sentences only: the chooser one tap away already carries the
    /// per-conversation invariant ("Existing chats keep the one they started on")
    /// in `DefaultGatewayPicker`'s own footer, and repeating it here would make
    /// the screen argue with itself about which sentence matters.
    private var defaultSelectorFooter: String? {
        if let name = viewModel.defaultSelectorUnavailableName {
            if DeviceCapabilities.isiPad {
                return String(localized: LocalizedStringResource(
                    "settings.personalAI.default.unavailable.footer.ipad",
                    defaultValue: "\(name) isn’t available on this iPad. Choose another default for chats outside Conduck, or wait if iCloud is still syncing."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
            return String(localized: LocalizedStringResource(
                "settings.personalAI.default.unavailable.footer.iphone",
                defaultValue: "\(name) isn’t available on this iPhone. Choose another default for chats outside Conduck, or wait if iCloud is still syncing."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
        if viewModel.defaultSelectorNeedsChoice {
            if DeviceCapabilities.isiPad {
                return String(localized: LocalizedStringResource(
                    "settings.personalAI.default.noChoice.footer.ipad",
                    defaultValue: "Choose a default gateway to start chats outside Conduck on this iPad."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
            return String(localized: LocalizedStringResource(
                "settings.personalAI.default.noChoice.footer.iphone",
                defaultValue: "Choose a default gateway to start chats outside Conduck on this iPhone."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
        return nil
    }
}
#endif
