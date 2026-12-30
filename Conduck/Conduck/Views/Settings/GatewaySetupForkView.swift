// SPDX-License-Identifier: Apache-2.0

// Conduck
// GatewaySetupForkView.swift
//
// Choose how to connect a server. Quick Connect from an existing editor
// keeps its two code actions and never creates another connection.

import SwiftUI

struct GatewaySetupForkView: View {
    /// The chosen gateway's name, if the editor already has one.
    var gatewayName: String? = nil
    let onCreateCode: () -> Void
    let onHaveCode: () -> Void
    var onEnterAddress: (() -> Void)? = nil

    private var titleText: Text {
        guard let gatewayName else {
            return Text(LocalizedStringResource(
                "gatewaySetup.fork.title.server",
                defaultValue: "Connect your server",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
            ))
        }

        let template = String(localized: LocalizedStringResource(
            "gatewaySetup.fork.title.named",
            defaultValue: "Connect %@"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        return Text(verbatim: String(format: template, gatewayName))
    }

    var body: some View {
        GatewayChoicePage(mascot: "conduck-scientist", title: titleText) { style in
            if let onEnterAddress {
                GatewayChoiceCard(
                    style: style,
                    icon: "qrcode.viewfinder",
                    title: LocalizedStringResource(
                        "gatewaySetup.chooser.setupCode",
                        defaultValue: "Use a setup code",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                    ),
                    subtitle: setupCodeSubtitle,
                    action: onHaveCode
                )
                .accessibilityIdentifier("guidedSetup.server.setupCode")

                GatewayChoiceCard(
                    style: style,
                    icon: "link",
                    title: LocalizedStringResource(
                        "gatewaySetup.chooser.address",
                        defaultValue: "Enter a server address",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                    ),
                    subtitle: LocalizedStringResource(
                        "gatewaySetup.chooser.address.subtitle",
                        defaultValue: "Use your server’s URL and a key if needed.",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                    ),
                    action: onEnterAddress
                )
                .accessibilityIdentifier("guidedSetup.server.address")
            } else {
                GatewayChoiceCard(
                    style: style,
                    icon: "sparkles",
                    title: "Create a setup code", // xcstrings: gateway-setup-fork
                    subtitle: "We'll walk you through it, step by step.", // xcstrings: gateway-setup-fork
                    emphasis: true,
                    action: onCreateCode
                )

                GatewayChoiceCard(
                    style: style,
                    icon: "qrcode.viewfinder",
                    title: "I already have a code", // xcstrings: gateway-setup-fork
                    subtitle: setupCodeSubtitle,
                    action: onHaveCode
                )
            }
        } help: {
            if onEnterAddress != nil {
                Button(action: onCreateCode) {
                    Text(LocalizedStringResource(
                        "gatewaySetup.server.help",
                        defaultValue: "Help me set up my server",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                    ))
                    .font(.body.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .pointerLink()
                .accessibilityIdentifier("guidedSetup.server.help")
            }
        }
    }

    private var setupCodeSubtitle: LocalizedStringResource {
        #if os(macOS)
        LocalizedStringResource(
            "gatewaySetup.chooser.setupCode.subtitle.mac",
            defaultValue: "Paste a code you already have.",
            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
        )
        #else
        LocalizedStringResource(
            "gatewaySetup.chooser.setupCode.subtitle",
            defaultValue: "Scan or paste a code you already have.",
            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
        )
        #endif
    }
}

#Preview {
    ZStack {
        SetupAtmosphereBackground()
        GatewaySetupForkView(
            gatewayName: "LiteLLM",
            onCreateCode: {},
            onHaveCode: {}
        )
    }
}
