// SPDX-License-Identifier: Apache-2.0

// Conduck
// GuidedGatewaySetupView.swift
//
// A shared connection guide for Settings on iPhone, iPad and Mac. The
// server path offers import, an address or setup help. A server
// address hands off to the Settings editor, and server setup walks through
// readiness, the helper, and commands. OpenRouter has its own hosted step.
//
// Quick Connect locks the importer to the editor's gateway, including a
// custom draft. A verified pairing or a completed OpenRouter connection ends
// on the shared success screen. The back stack follows the path taken here.

import SwiftUI

struct GuidedGatewaySetupView: View {
    static let compatibilityURL = URL(string: Constants.websiteURL + "compatibility/")!

    /// Use the caller's live model so changes reach the Settings screen.
    @Bindable var viewModel: SettingsViewModel
    let initialPath: GatewayPath?
    let onDismiss: () -> Void
    /// nil opens a blank editor. A named preset opens its existing editor.
    let onEnterServerAddress: (RemoteAgentBackend?) -> Void

    enum Step: Hashable {
        case chooser
        case fork
        case readiness
        case adapter
        case headsUp
        case helper
        case commands
        case success(RemoteAgentRef?)
        case hostedModel
        case hostedModelEdit
    }

    /// Top band the step content reserves for the Back / ✕ chrome this view
    /// overlays on top of it, plus a lead-in gap so the mascot never reads as
    /// level with the buttons. Derived from the chrome's own geometry below:
    /// its top padding (8 iOS / 16 macOS) + the 44pt circle + the gap.
    /// Published to the scaffold via `\.onboardingChromeInset`.
    private static var chromeInset: CGFloat {
        #if os(macOS)
        16 + 44 + 24
        #else
        8 + 44 + 20
        #endif
    }

    /// Current step, seeded from `initialPath` on first build.
    @State private var step: Step

    /// Visited steps, oldest → newest. Back pops this; non-empty == Back shows.
    @State private var backStack: [Step] = []

    /// Tracks navigation direction for the slide transition.
    private enum NavigationDirection { case forward, backward }
    @State private var navigationDirection: NavigationDirection = .forward

    /// Pairing import can open from the server or commands step.
    @State private var showingPairingImport = false

    /// Set by a VERIFIED-CONNECTED import (`PairingImportSheet.onConnected`, which
    /// fires only when the gateway stage passed — not on a mere save or an
    /// unresolved cert). Consumed on sheet dismiss to advance to `success(ref)`.
    /// `nil` = no connected import (stay put — a failed import shows the sheet's own
    /// recovery, never a false "Connected").
    @State private var connectedRef: RemoteAgentRef?

    init(
        viewModel: SettingsViewModel,
        initialPath: GatewayPath?,
        onDismiss: @escaping () -> Void,
        onEnterServerAddress: @escaping (RemoteAgentBackend?) -> Void
    ) {
        self.viewModel = viewModel
        self.initialPath = initialPath
        self.onDismiss = onDismiss
        self.onEnterServerAddress = onEnterServerAddress
        _step = State(initialValue: Self.initialStep(initialPath: initialPath))
    }

    static func initialStep(initialPath: GatewayPath?) -> Step {
        switch initialPath {
        case .later, .none:
            return .chooser
        case .selfHosted:
            return .fork
        case .hostedModel, .quickConnect(target: .builtin(.openrouter), needsSetup: _):
            return .hostedModel
        case .quickConnect(target: .custom, needsSetup: true):
            return .fork
        case .quickConnect:
            return .commands
        }
    }

    /// Keep a draft with an empty name on the generic fork title.
    static func forkGatewayName(initialPath: GatewayPath?, customs: [CustomGateway]) -> String? {
        guard case .quickConnect(let target, _) = initialPath,
              case .custom(let id) = target,
              let name = customs.first(where: { $0.id == id })?.name
        else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A Quick Connect import replaces or completes the selected ref. The
    /// pairing sheet owns its kind check and confirmation before overwrite.
    static func pairingTarget(initialPath: GatewayPath?) -> RemoteAgentRef? {
        guard case .quickConnect(let target, _) = initialPath,
              target != .builtin(.openrouter)
        else { return nil }
        return target
    }

    // Quick Connect belongs to its editor. Even an unnamed draft has a
    // locked target, so neither the address action nor a preset can switch it.
    private var allowsNewConnection: Bool {
        Self.pairingTarget(initialPath: initialPath) == nil
    }

    var body: some View {
        ZStack {
            SetupAtmosphereBackground()

            stepContent
                // Longer instructions start at the top. The two short choice
                // pages center their options within the same chrome insets.
                // Reserve the band the Back / ✕ circles below are overlaid
                // into, so tall steps can't render level with them. On the big
                // canvases (macOS / iPad-regular) `.top` also opts the scaffold
                // into its height-capped PANEL: the whole step (content + pinned
                // footer) is bounded and centered below the chrome band, so a
                // tall window never strands the CTA at its bottom edge.
                .environment(\.onboardingStepPlacement, .top)
                .environment(\.onboardingChromeInset, Self.chromeInset)
                .id(step)
                .transition(.asymmetric(
                    insertion: .move(edge: navigationDirection == .forward ? .trailing : .leading)
                        .combined(with: .opacity),
                    removal: .move(edge: navigationDirection == .forward ? .leading : .trailing)
                        .combined(with: .opacity)
                ))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Back affordance — shown whenever there's a previous step to unwind
            // to. The back-stack is empty on the entry step and after reaching
            // `success` (which clears it), so Close is then the only exit.
            .overlay(alignment: .topLeading) {
                if !backStack.isEmpty {
                    Button(action: back) {
                        Image(systemName: "arrow.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(AppColors.textEmphasis)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(AppColors.backgroundSecondary))
                    }
                    // Circular wash to match the drawn circle: a rounded-square
                    // one would tint only the corner slivers outside it.
                    .pointerIconButton(size: 44, shape: .circle)
                    .accessibilityLabel(Text(LocalizedStringResource(
                        "settings.guidedSetup.back",
                        defaultValue: "Go Back"
                    , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
                    #if os(macOS)
                    .padding(.top, 16)
                    .padding(.leading, 24)
                    #else
                    .padding(.top, 8)
                    .padding(.leading, 16)
                    #endif
                }
            }
            // Close affordance — always available to bail out of the guide.
            .overlay(alignment: .topTrailing) {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(AppColors.textEmphasis)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(AppColors.backgroundSecondary))
                }
                // Circular wash — same reason as the Back circle above.
                .pointerIconButton(size: 44, shape: .circle)
                .accessibilityLabel(Text(LocalizedStringResource(
                    "settings.guidedSetup.close",
                    defaultValue: "Close"
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
                #if os(macOS)
                .padding(.top, 16)
                .padding(.trailing, 24)
                #else
                .padding(.top, 8)
                .padding(.trailing, 16)
                #endif
            }
        }
        // The importer overlays the current step. Advance to success only
        // when it dismisses after a verified connection.
        //
        // `onImported` is deliberately NOT wired: a bare commit is not enough to
        // show a success screen that claims the gateway works, and the editor
        // behind this cover learns about the commit from
        // `SettingsViewModel.remoteAgentCommitEpoch` (bumped inside
        // `saveRemoteAgent`, so it covers this sheet AND the hosted-model step),
        // not from a callback this view would have to relay.
        .sheet(isPresented: $showingPairingImport, onDismiss: {
            // Advance to success ONLY on a verified connection (`connectedRef`),
            // carrying the ref so the success screen names the gateway + its
            // default/file-sharing state. A failed import leaves `connectedRef`
            // nil → stay put (the sheet showed its own recovery). A certificate
            // refusal is one such failure: it is terminal and ends the import
            // before stage 1, never a pending state this flow waits on.
            if let ref = connectedRef {
                connectedRef = nil
                goToSuccess(ref)
            }
        }) {
            PairingImportSheet(
                viewModel: viewModel,
                lockedTarget: Self.pairingTarget(initialPath: initialPath),
                onConnected: { connectedRef = $0 },
                // "Open manual settings" after a failed import: close the whole
                // guided flow back to the Personal AI list, where the just-saved
                // (failing) gateway is now a row the user can open + fix. No new
                // draft is minted (that would orphan the saved config).
                onOpenManualSettings: { onDismiss() }
            )
        }
    }

    // MARK: - Step Content

    @ViewBuilder
    private var stepContent: some View {
        switch step {
        case .chooser:
            GatewayChooserStepView(
                onServer: { goTo(.fork) },
                onHostedModel: { goTo(.hostedModel) }
            )

        case .fork:
            GatewaySetupForkView(
                gatewayName: Self.forkGatewayName(
                    initialPath: initialPath,
                    customs: viewModel.customGateways
                ),
                onCreateCode: { goTo(.readiness) },
                onHaveCode: openPairingImport,
                onEnterAddress: allowsNewConnection ? { onEnterServerAddress(nil) } : nil
            )

        case .readiness:
            GatewayReadinessView(
                proceed: continueToHelper,
                onAdapter: { goTo(.adapter) },
                onChoosePreset: allowsNewConnection ? onEnterServerAddress : nil
            )

        case .adapter:
            GatewayAdapterBriefView(proceed: continueToHelper)

        case .headsUp:
            GatewayHeadsUpView(proceed: { goTo(.helper) })

        case .helper:
            GatewayHelperTrustView(proceed: { goTo(.commands) })

        case .commands:
            GatewayCommandsView(onScanOrPaste: openPairingImport)

        case .success(let ref):
            // A gateway CONNECTED during THIS session — a verified pairing import
            // (self-hosted lanes) or a completed OpenRouter save (hosted). The ref is
            // carried in so the screen names it. Only exits are the footer Done
            // (`proceed`) and the top-trailing Close.
            GatewaySetupSuccessView(
                viewModel: viewModel,
                connectedRef: ref,
                proceed: onDismiss
            )

        case .hostedModel:
            // Hosted-model (OpenRouter) detail. The screen classifies itself after
            // hydration: first-time → editable setup body; already-configured →
            // a "you're set up — what to change?" manage card.
            //   onConnected — FIRST-TIME connect only, and only once `saveRemoteAgent`
            //     COMPLETED (never on a bare probe pass): advance to the shared
            //     success screen, so the hosted lane confirms itself like every other
            //     lane instead of silently dismissing.
            //   proceed (onDismiss) — the manage card's Done: nothing connected this
            //     session, so there is nothing to confirm; close the flow.
            //   onEdit (manage only) — push the dedicated edit step.
            HostedModelGatewayStepView(
                viewModel: viewModel,
                proceed: onDismiss,
                onConnected: { goToSuccess(.builtin(.openrouter)) },
                onEdit: { goTo(.hostedModelEdit) }
            )

        case .hostedModelEdit:
            // The dedicated edit screen pushed from the manage card. On a
            // successful save it pops back to `.hostedModel` (the manage card,
            // which remounts + re-probes). Cancel = the top-leading Back chrome.
            HostedModelEditStepView(
                viewModel: viewModel,
                onSaved: { back() }
            )
        }
    }

    // MARK: - Navigation

    private func openPairingImport() {
        connectedRef = nil
        showingPairingImport = true
    }

    private func continueToHelper() {
        #if os(macOS)
        goTo(.helper)
        #else
        goTo(.headsUp)
        #endif
    }

    /// Forward navigation: remember the current step, then slide to `next`.
    private func goTo(_ next: Step) {
        backStack.append(step)
        navigationDirection = .forward
        withAnimation(.easeInOut(duration: 0.3)) {
            step = next
        }
    }

    /// Back: pop the most recent step off the stack and slide back to it. No-op
    /// when the stack is empty (the Back chrome is hidden in that case).
    private func back() {
        guard let previous = backStack.popLast() else { return }
        navigationDirection = .backward
        withAnimation(.easeInOut(duration: 0.3)) {
            step = previous
        }
    }

    /// Advance to the shared success step and clear the back-stack — success is a
    /// terminal screen whose only exits are the footer Done and Close. Called from
    /// every path that connects a gateway: the pairing-import sheet (self-hosted
    /// lanes) and the hosted step's completed save.
    private func goToSuccess(_ ref: RemoteAgentRef?) {
        navigationDirection = .forward
        withAnimation(.easeInOut(duration: 0.3)) {
            step = .success(ref)
        }
        backStack.removeAll()
    }
}

#Preview {
    GuidedGatewaySetupView(
        viewModel: SettingsViewModel(),
        initialPath: nil,
        onDismiss: {},
        onEnterServerAddress: { _ in }
    )
}
