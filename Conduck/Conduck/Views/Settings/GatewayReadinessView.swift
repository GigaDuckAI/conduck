// SPDX-License-Identifier: Apache-2.0

// Conduck
// GatewayReadinessView.swift
//
// The setup helper needs a running OpenAI-compatible AI server. A server that
// answers only on its own machine can start here. If an AI has no compatible
// API, the adapter brief explains how to add one.

import SwiftUI

struct GatewayReadinessView: View {
    let proceed: () -> Void
    let onAdapter: () -> Void
    var onChoosePreset: ((RemoteAgentBackend) -> Void)? = nil

    var body: some View {
        VStack(spacing: 20) {
            Image("conduck-detective")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .onboardingMascot()

            Text(LocalizedStringResource(
                "gatewaySetup.readiness.serverRunning",
                defaultValue: "Is your AI server running?",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
            ))
            .onboardingScaledFont(.title2, weight: .bold)
            .foregroundStyle(AppColors.textEmphasis)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 0) {
                    Text(LocalizedStringResource(
                        "gatewaySetup.readiness.serverRequired",
                        defaultValue: "Start with a running OpenAI-compatible server.",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                    ))
                    .fixedSize(horizontal: false, vertical: true)

                    InfoTipButton(tip: GatewayFieldTips.runningAsServer)
                }
                Text(LocalizedStringResource(
                    "gatewaySetup.readiness.localServer",
                    defaultValue: "A local server is fine. The setup helper can make it reachable from this device.",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                ))
                .fixedSize(horizontal: false, vertical: true)
            }
            .onboardingScaledFont(.subheadline)
            .foregroundStyle(AppColors.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onboardingCardPadding()
            .glassCardBackground()

            VStack(spacing: 10) {
                OnboardingChoiceCard(
                    icon: "server.rack",
                    title: LocalizedStringResource(
                        "Yes, it's running", defaultValue: "Yes, it's running",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                    ),
                    subtitle: LocalizedStringResource(
                        "gatewaySetup.readiness.running.subtitle",
                        defaultValue: "Continue to create a setup code.",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                    ),
                    action: proceed
                )
                .accessibilityIdentifier("guidedSetup.readiness.proceed")

                OnboardingChoiceCard(
                    icon: "cpu",
                    title: LocalizedStringResource(
                        "gatewaySetup.readiness.adapter",
                        defaultValue: "I need an adapter",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                    ),
                    subtitle: LocalizedStringResource(
                        "gatewaySetup.readiness.adapter.subtitle",
                        defaultValue: "Connect a script or an AI without a compatible API.",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                    ),
                    action: onAdapter
                )
                .accessibilityIdentifier("guidedSetup.readiness.adapterEscape")
            }

            VStack(spacing: 12) {
                if let onChoosePreset {
                    Menu {
                        Button { onChoosePreset(.openclaw) } label: {
                            Text(LocalizedStringResource(
                                "gatewaySetup.chooser.preset.openClaw", defaultValue: "OpenClaw manual setup",
                                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        }
                        Button { onChoosePreset(.hermes) } label: {
                            Text(LocalizedStringResource(
                                "gatewaySetup.chooser.preset.hermes", defaultValue: "Hermes manual setup",
                                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        }
                    } label: {
                        Text(LocalizedStringResource(
                            "gatewaySetup.server.manualPresets", defaultValue: "Manual presets",
                            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    }
                    .accessibilityIdentifier("guidedSetup.readiness.presets")
                }
                Link(destination: URL(string: Constants.setupGuideURL)!) {
                    Text(LocalizedStringResource(
                        "gatewaySetup.chooser.setupGuide", defaultValue: "Setup guide",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
                .pointerLink()

                Link(destination: GuidedGatewaySetupView.compatibilityURL) {
                    Text(LocalizedStringResource(
                        "gatewaySetup.browseCompatibleSystems", defaultValue: "Browse compatible systems",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
                .pointerLink()
            }
            .onboardingScaledFont(.footnote)
        }
        .padding(.horizontal, 32)
        .onboardingStepLayout { EmptyView() }
    }
}

#Preview {
    ZStack {
        SetupAtmosphereBackground()
        GatewayReadinessView(proceed: {}, onAdapter: {})
    }
}
