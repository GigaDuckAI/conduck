// SPDX-License-Identifier: Apache-2.0

// Conduck
// GatewayHeadsUpView.swift
//
// The terminal handoff for iPhone and iPad. Show the common setup page in
// a form the user can type or copy on the computer running their AI.

import SwiftUI

struct GatewayHeadsUpView: View {
    /// Advance to the helper step.
    let proceed: () -> Void

    var body: some View {
        VStack(spacing: 24) {
            // Character — waving: the literal "heads up!" gesture.
            Image("conduck-waving")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .onboardingMascot()

            // Title
            Text(LocalizedStringResource(
                "gatewaySetup.headsUp.title",
                defaultValue: "Quick heads-up"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            .onboardingScaledFont(.title2, weight: .bold)
            .foregroundStyle(AppColors.textEmphasis)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 32)

            bodyCard
        }
        .onboardingStepLayout {
            footer
        }
    }

    // MARK: - Body card

    /// Show a selectable URL so it can also be copied or shared.
    private var bodyCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(LocalizedStringResource(
                "gatewaySetup.headsUp.terminalBody",
                defaultValue: "Run the setup command in a terminal on the computer that hosts your AI. Open this page on that computer to follow along."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            .onboardingScaledFont(.subheadline)
            .foregroundStyle(AppColors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: (Constants.setupGuideURL + "agent/").replacingOccurrences(of: "https://", with: ""))
                .onboardingScaledFont(.subheadline, weight: .semibold, design: .monospaced)
                .foregroundStyle(AppColors.textEmphasis)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(AppColors.cardBackgroundElevated)
                )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onboardingCardPadding()
        .glassCardBackground()
        .padding(.horizontal, 32)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guidedSetup.headsUp.card")
    }

    // MARK: - Pinned footer (single filled CTA)

    private var footer: some View {
        Button(action: proceed) {
            Text(LocalizedStringResource(
                "gatewaySetup.headsUp.cta",
                defaultValue: "Got it — continue"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .onboardingScaledFont(.headline)
                .foregroundColor(AppColors.textEmphasis)
                .frame(maxWidth: Constants.Layout.buttonMaxWidth)
                .padding(.vertical, 16)
                .background(Color.accentColor)
                .cornerRadius(14)
        }
        .primaryCTAButton()
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Constants.Layout.horizontalPadding)
        .accessibilityIdentifier("guidedSetup.headsUp.continue")
    }
}

#Preview {
    ZStack {
        SetupAtmosphereBackground()
        GatewayHeadsUpView(proceed: {})
    }
}
