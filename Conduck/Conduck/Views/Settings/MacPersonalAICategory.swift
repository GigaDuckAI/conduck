// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
// Conduck
// MacPersonalAICategory.swift
//
// macOS Settings → Personal AI category. Mirrors the iOS
// `PersonalAISettingsView`: a "Default for new chats" selector (the single
// place to pick which gateway new conversations start on) + a gateway LIST whose
// rows are configure-only (tap → a roomy per-gateway config detail via a
// `NavigationStack` inside the full-window Settings mode swap). Status is
// discrete and BINARY — a quiet green check via `SettingsStatusMark`, or nothing
// at all; no colored pills, no in-row set-default, and no third "unfinished"
// state. The "Default" caption rides either state (so a default that cannot send
// stays identifiable), suppressed only while nothing at all is configured.
//
// Content sits on the shared settings rail (720pt max width, centered, 28pt
// horizontal padding) as a stack of hand-drawn `SettingsCard` sections rather
// than a grouped `Form`: the card applies no padding around its rows, so a
// row's live frame IS the card's full bleed and the hover wash fills the whole
// row (`MacSettingsCard.swift` carries the measurements). Section headers take
// the card's own 13pt semibold secondary treatment — the zone-header prominence
// `RemoteAgentConfigBody` applies — so list and editor read as one surface.
//
// Global pickers (Playback / Session / Attachments) live in `MacGeneralCategory`
// per the plan's clean grouping — NOT here.

import SwiftUI

/// Navigation route for the macOS Personal AI category — the "Default for new
/// chats" chooser or a per-gateway config detail (mirrors the iOS screen).
private enum MacPersonalAIRoute: Hashable {
    case defaultChooser
    case configure(RemoteAgentRef)
}

struct MacPersonalAICategory: View {
    @Bindable var viewModel: SettingsViewModel

    /// Drives all pushes — the default chooser + a gateway config detail.
    @State private var route: MacPersonalAIRoute?

    /// The guided-setup presentation, OWNED by `MainWindowView` and threaded down
    /// through `MacSettingsView`. On macOS the guided flow is a FULL-WINDOW overlay
    /// at the window root (a `.sheet` is always an inset panel and can't go
    /// edge-to-edge), so this category only TRIGGERS it (`isPresented = true`).
    @Binding var guidedHost: GuidedGatewayHostState

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(LocalizedStringResource("settings.mac.personalAI.title", defaultValue: "Personal AI", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(AppColors.textEmphasis)
                        .padding(.horizontal, 28)
                        .padding(.top, 28)

                    // The section stack owns the gap BETWEEN cards; each card
                    // owns the gap to its own header and footer. Nothing here
                    // pads a card horizontally — a card's rows are live to its
                    // edges, and padding applied out here would be dead.
                    VStack(alignment: .leading, spacing: SettingsCardMetrics.sectionSpacing) {
                        if viewModel.hasLoadedRemoteAgentState {
                            PersonalAIConnections(viewModel: viewModel, onAdd: { guidedHost.present() }) {
                                route = .configure($0)
                            }
                            defaultSelector
                            StreamRepliesSettingsSection(rows: viewModel.savedConnectionRows)
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.bottom, 28)
                }
                // The shared settings content rail — the same column width
                // `RemoteAgentConfigBody`'s editor takes, so the list and the
                // pushed editor read as one surface. Applied to the stack INSIDE
                // the ScrollView (never to the ScrollView itself, which would
                // shrink the scroll surface) and after that stack's own padding.
                .macSettingsRail()
            }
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
                        // user-choice writer, which also retires the sticky
                        // last-used pointer and acknowledges any pending adoption
                        // notice. Never call `SettingsManager.setDefaultRemoteAgentRef`
                        // from here.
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
                    // The editor supplies its own `bufferedEditorChrome` macOS
                    // header (toolbar hidden), so no `.navigationTitle` here.
                    RemoteAgentConfigBody(viewModel: viewModel, ref: ref, guidedHost: $guidedHost)
                }
            }
        }
    }

    // MARK: - Default selector (the single "which gateway" surface)

    /// The "Default for new chats → <gateway>" selector, the one
    /// canonical place to choose the gateway new conversations start on (mirrors
    /// the Voice STT/TTS selectors). Tapping opens the chooser.
    @ViewBuilder
    private var defaultSelector: some View {
        // Two spellings of ONE card rather than a footer that renders an empty
        // view: `SettingsCard` pads a non-nil footer slot by `footerGap`, so an
        // empty one leaves 6pt of dead air under the card. Everything but the
        // footer is shared.
        if let footer = defaultSelectorFooter {
            SettingsCard {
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
            SettingsCard {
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
        // The standard row height, unconditionally: this row's value is ALWAYS one
        // line now. It used to grow to 64pt for the ⚠ + "Needs setup" second line
        // an unavailable default drew; that line is gone, so the allowance would
        // only pad an empty row on the one state a user most needs to read.
        .settingsCardRowButton()
    }

    // Header, not row — see the iOS twin in `PersonalAISettingsView`. On
    // macOS the tip also carries `.help(…)`, so hovering surfaces the same
    // text without a click.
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
    /// Broken first — a named gateway is the more specific fact — then the
    /// nothing-chosen state. Twin of `PersonalAISettingsView.defaultSelectorFooter`;
    /// the two must stay in lockstep.
    ///
    /// Two sentences only: the chooser one tap away already carries the
    /// per-conversation invariant ("Existing chats keep the one they started on")
    /// in `DefaultGatewayPicker`'s own footer.
    private var defaultSelectorFooter: String? {
        if let name = viewModel.defaultSelectorUnavailableName {
            return String(localized: LocalizedStringResource(
                "settings.personalAI.default.unavailable.footer.mac",
                defaultValue: "\(name) isn’t available. For menu bar chats, choose another default or wait if iCloud is still syncing."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
        if viewModel.defaultSelectorNeedsChoice {
            return String(localized: LocalizedStringResource(
                "settings.personalAI.default.noChoice.footer.mac",
                defaultValue: "Choose a default gateway to start chats from the menu bar or Shortcuts."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
        return nil
    }
}
#endif
