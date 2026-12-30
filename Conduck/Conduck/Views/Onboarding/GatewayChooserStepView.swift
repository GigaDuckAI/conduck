// SPDX-License-Identifier: Apache-2.0

// Conduck
// GatewayChooserStepView.swift
//
// Only choose where to connect here. Server credentials, pairing and
// setup help belong to the server step. Hosted sign-in goes straight to
// OpenRouter's existing sign-in and API key screen.

import SwiftUI

struct GatewayChooserStepView: View {
    let onServer: () -> Void
    let onHostedModel: () -> Void

    var body: some View {
        GatewayChoicePage(
            mascot: "conduck-astronaut",
            title: Text(LocalizedStringResource(
                "gatewaySetup.chooser.title",
                defaultValue: "Connect your AI",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
            ))
        ) { style in
            GatewayChoiceCard(
                style: style,
                icon: "server.rack",
                title: LocalizedStringResource(
                    "gatewaySetup.chooser.server",
                    defaultValue: "Connect a server",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                ),
                subtitle: LocalizedStringResource(
                    "gatewaySetup.chooser.server.subtitle",
                    defaultValue: "Use a setup code or enter an address.",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                ),
                action: onServer
            )
            .accessibilityIdentifier("guidedSetup.chooser.server")

            GatewayChoiceCard(
                style: style,
                icon: "cloud",
                title: LocalizedStringResource(
                    "gatewaySetup.chooser.openRouter",
                    defaultValue: "Use OpenRouter",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                ),
                subtitle: LocalizedStringResource(
                    "gatewaySetup.chooser.openRouter.subtitle",
                    defaultValue: "Sign in or enter an API key.",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                ),
                action: onHostedModel
            )
            .accessibilityIdentifier("guidedSetup.chooser.openRouter")
        } help: {
            EmptyView()
        }
    }
}

#Preview {
    ZStack {
        SetupAtmosphereBackground()
        GatewayChooserStepView(onServer: {}, onHostedModel: {})
    }
}
