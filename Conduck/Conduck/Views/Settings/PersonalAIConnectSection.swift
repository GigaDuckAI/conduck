// SPDX-License-Identifier: Apache-2.0

// Conduck
// PersonalAIConnectSection.swift
//
// The same saved list and connection actions appear on iPhone, iPad and
// Mac. Use the platform card for Mac pointer targets and a grouped Section
// for iOS. Only the empty list needs the introductory hint and emphasis.

import SwiftUI

struct PersonalAIConnections: View {
    let viewModel: SettingsViewModel
    let onAdd: () -> Void
    let onEdit: (RemoteAgentRef) -> Void

    var body: some View {
        #if os(macOS)
        SettingsCard { rows } header: { header }
        #else
        Section { rows } header: { header }
        #endif
    }

    private var header: some View {
        Text(LocalizedStringResource(
            "settings.personalAI.connections", defaultValue: "My connections",
            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
    }

    @ViewBuilder
    private var rows: some View {
        let saved = viewModel.savedConnectionRows
        ForEach(saved) { row in
            Button { onEdit(row.ref) } label: {
                HStack(spacing: 12) {
                    GatewayBadge(ref: row.ref, customs: viewModel.customGateways)
                        .accessibilityHidden(true)
                    Text(verbatim: row.displayName)
                        .font(.body)
                        .foregroundStyle(row.configured ? AppColors.textPrimary : AppColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    SettingsStatusMark(
                        configured: row.configured,
                        caption: row.isDefault && viewModel.hasAnyConfiguredRemoteAgent
                            ? LocalizedStringResource("settings.remoteAgent.list.pill.default", defaultValue: "Default", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                            : nil
                    )
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(AppColors.textTertiary)
                        .accessibilityHidden(true)
                }
                #if os(iOS)
                .padding(.vertical, 2)
                #endif
                .contentShape(Rectangle())
            }
            .settingsCardRowButton()
            .accessibilityIdentifier("settings.personalAI.row.\(row.ref.rawString)")
        }
        PersonalAIConnectRows(emphasized: saved.isEmpty, onGuidedSetup: onAdd)
    }
}

/// Only the explicit default warning offers this action, outside the list.
struct MissingDefaultAction: View {
    let name: String
    let edit: () -> Void

    var body: some View {
        Button(action: edit) {
            Label(LocalizedStringResource(
                "settings.personalAI.reviewDefault", defaultValue: "Review \(name)",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                systemImage: "slider.horizontal.3")
                .foregroundStyle(AppColors.guidedSetupBlue)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .settingsCardRowButton()
    }
}

struct PersonalAIConnectRows: View {
    let emphasized: Bool
    /// Present the guided-setup chooser (`GuidedGatewaySetupView`, `initialPath: nil`).
    let onGuidedSetup: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Sheen travel, 0 (off the leading edge) → 1 (off the trailing edge).
    @State private var sweepPhase: CGFloat = 0
    /// One sweep per appearance — never a loop.
    @State private var hasSwept = false

    var body: some View {
        Button(action: onGuidedSetup) {
            HStack(spacing: 12) {
                Image(systemName: emphasized ? "wand.and.stars" : "plus.circle.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppColors.guidedSetupBlue)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(emphasized
                        ? LocalizedStringResource(
                            "settings.personalAI.connect.guidedSetup.label",
                            defaultValue: "Guided Setup",
                            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                        : LocalizedStringResource(
                            "settings.personalAI.addConnection",
                            defaultValue: "Add connection",
                            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppColors.guidedSetupBlue)

                    if emphasized {
                        Text(LocalizedStringResource(
                            "settings.personalAI.connect.guidedSetup.subtitle",
                            defaultValue: "Connect your AI in a few steps.",
                            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .font(.footnote)
                            .foregroundStyle(AppColors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                // Matches the navigable rows around it — this row goes somewhere,
                // so it should say so.
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AppColors.textTertiary)
            }
            // Span the full row so the tap target isn't just the label's intrinsic
            // width — without this, a tap on the right (empty) half of the row
            // misses the button entirely.
            .frame(maxWidth: .infinity, alignment: .leading)
            #if !os(macOS)
            // The ONLY source of extra vertical room this label gets inside an
            // iOS `Form` row — no row-style minHeight reaches a label there —
            // and it sits INSIDE the label so it grows the button's own frame
            // instead of insetting the button within the row. `listRowBackground`
            // paints the full row rect, so padding applied outside the
            // buttonStyle would leave 8pt of visible-but-dead card at the top
            // and bottom edges.
            .padding(.vertical, 4)
            #endif
            // macOS takes no label padding: `.settingsCardRowButton()` below
            // raises the live frame past this ~31pt two-line block
            // (`.body.weight(.semibold)` ~16pt over `.footnote` ~13pt, 2pt
            // apart) and vertically CENTERS the label inside it
            // (`Alignment.leading` pins only the horizontal axis; its vertical
            // component is `.center`), so the taller frame supplies symmetric
            // breathing room rather than the label padding its own content.
            .contentShape(Rectangle())
        }
        #if os(macOS)
        .settingsCardRowButton(minHeight: emphasized ? 64 : SettingsCardMetrics.rowMinHeight)
        #else
        .choiceCardButton(cornerRadius: 10)
        #endif
        .accessibilityIdentifier("settings.personalAI.guidedSetup")
        #if os(macOS)
        // `SettingsCard` renders rows in a plain `VStack`, never a `List`/`Form`,
        // and `.listRowBackground` attaches a list-row trait only those two ever
        // collect (`MacSettingsCard.swift`'s header measures that whole modifier
        // family at zero effect outside one) — so `.background` is what paints
        // the emphasis here. Attached AFTER `.settingsCardRowButton()`, it is
        // proposed the SAME size as that style's already-widened full-bleed
        // frame, so the tint reaches the card's edges. It draws BEHIND, never in
        // front: `SettingsRowButtonStyle.RowBody` paints the hover wash as an
        // `.overlay` on the label, and an overlay always composites on top of a
        // background on that same view, so the wash still lights up over the
        // tint on hover. It cannot steal the tap either — a background sits
        // outside the Button's `.contentShape`-declared hit region (declared
        // last, inside the style, over the label alone) and adds no gesture of
        // its own, and the sheen is already `.allowsHitTesting(false)`.
        .background {
            if let emphasisBackground {
                emphasisBackground
            }
        }
        #else
        // `nil` restores the platform's default row card — the calm state. The
        // sheen lives in the row BACKGROUND rather than masked over the label, so
        // it cannot touch hit-testing or VoiceOver: the whole card catches the
        // light (a foil card tilted to a lamp), the text sits on top untouched.
        .listRowBackground(emphasisBackground)
        #endif
        .onAppear { startSweepIfNeeded() }
        // `emphasized` flips false→true when the VM hydrates, which can land AFTER
        // `.onAppear` — so the sweep must also be armed on that transition, or the
        // unconfigured user (the only one it's for) would never see it.
        .onChange(of: emphasized) { _, _ in startSweepIfNeeded() }
    }

    // MARK: - Emphasis

    /// `nil` → default row card (calm). Typed `AnyView?` because `listRowBackground`
    /// keys "use the default" off a nil view, and `EmptyView` is NOT that — it would
    /// render a transparent row and strip the card entirely. macOS reads the same
    /// optional through `if let` inside a `.background`, where nil simply paints
    /// nothing over `SettingsCard`'s own fill.
    private var emphasisBackground: AnyView? {
        guard emphasized else { return nil }
        return AnyView(
            ZStack {
                AppColors.guidedSetupBlue.opacity(0.16)
                if !reduceMotion {
                    sheen
                }
            }
            // Blend the sheen against the blue tint (not against whatever the list
            // paints behind the row), then clip the rotated band to the card.
            .compositingGroup()
            .clipped()
        )
    }

    /// One diagonal specular band, swept once across the card.
    private var sheen: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let band: CGFloat = 120

            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0), location: 0),
                    .init(color: .white.opacity(0.30), location: 0.5),
                    .init(color: .white.opacity(0), location: 1)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            // Overheight so the rotated band still covers the card's full height.
            .frame(width: band, height: geo.size.height * 2.6)
            .rotationEffect(.degrees(18))
            // Center travels from fully off the leading edge to fully off the trailing one.
            .position(
                x: -band + sweepPhase * (width + band * 2),
                y: geo.size.height / 2
            )
            .blendMode(.plusLighter)
        }
        .allowsHitTesting(false)
    }

    /// Arms the single sweep. Idempotent — `hasSwept` makes a second call a no-op,
    /// so `.onAppear` + the hydration `.onChange` can both fire safely.
    private func startSweepIfNeeded() {
        guard emphasized, !reduceMotion, !hasSwept else { return }
        hasSwept = true
        // A beat of delay so the eye has landed on the screen before it glints.
        withAnimation(.easeInOut(duration: 1.15).delay(0.35)) {
            sweepPhase = 1
        }
    }
}
