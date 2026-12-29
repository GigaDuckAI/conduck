// SPDX-License-Identifier: Apache-2.0

// Conduck
// CustomGatewayHelpSheet.swift
//
// The custom lane's answer to the self-hosted lanes' credential-help sheet —
// with a deliberately DIFFERENT promise. OpenClaw/Hermes can say "where do I
// FIND these" because their `GatewayCredentialSource` knows the config file and
// token key by name; an arbitrary server has no such descriptor, and a button
// that promises discovery then answers "consult your server's docs" would teach
// the reader that help affordances here sometimes say nothing — a tax on the
// sheets that DO deliver. So this sheet promises EXPLANATION ("what do I
// enter") and keeps it with first-party facts only: Conduck's own URL contract,
// where auth can live in general, and the adapter path for an AI that isn't a
// server yet.
//
// The split is by the user's CURRENT CAPABILITY (already have an
// OpenAI-compatible API vs not a server yet), not by which framework they
// picked: the correct answer is the same across LiteLLM/Ollama/vLLM/…, and
// per-framework facts (master-key flags, default auth) drift with third-party
// releases — stale "help" is worse than none. Framework names appear as
// recognition examples only; Test Connection stays the authority.
//
// The adapter card shares `GatewayAdapterBriefView.clipboardBrief` (and the
// same build-guide + contract URLs) rather than carrying its own copy of the
// brief — two briefs would drift. It deliberately does NOT embed that view itself: it
// belongs to the guided flow's state machine ("My adapter is running —
// continue"), the wrong navigation contract inside an editor sheet.

import SwiftUI

struct CustomGatewayHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    /// Transient "Copied" confirmation on the copy button (same pattern as
    /// `GatewayAdapterBriefView` / `ConduckConnectCommandBlock`).
    @State private var didCopy: Bool = false
    @State private var showsTroubleshooting = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    intro
                    apiServerCard
                    adapterCard
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(Text(LocalizedStringResource(
                "settings.remoteAgent.customHelp.title",
                defaultValue: "What do I enter?"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedStringResource(
                        "settings.remoteAgent.customHelp.done",
                        defaultValue: "Done"
                    , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) {
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: - Sections

    private var intro: some View {
        Text(LocalizedStringResource(
            "settings.remoteAgent.customHelp.intro",
            defaultValue: "Both values describe your own server. Pick the situation that matches yours."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        .font(.subheadline)
        .foregroundStyle(AppColors.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Path 1: an OpenAI-compatible API already exists (a framework OR a
    /// finished adapter — same answer either way). Only Conduck-owned facts:
    /// reachable-from-this-device, base address, where a password CAN live.
    /// Keep port and proxy troubleshooting inside this card, behind a disclosure
    /// so the two field answers and the alternative path are easy to find.
    private var apiServerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            cardHeader(
                systemImage: "server.rack",
                title: LocalizedStringResource(
                    "settings.remoteAgent.customHelp.api.header",
                    defaultValue: "I already run an OpenAI-compatible server"
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            )
            Text(LocalizedStringResource(
                "settings.remoteAgent.customHelp.api.examples",
                defaultValue: "LiteLLM, Ollama, vLLM, LM Studio — or an adapter you built."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            .font(.footnote)
            .foregroundStyle(AppColors.textTertiary)
            .fixedSize(horizontal: false, vertical: true)

            subLabel(LocalizedStringResource(
                "settings.remoteAgent.customHelp.api.url.label",
                defaultValue: "Gateway URL"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            bodyText(LocalizedStringResource(
                "settings.remoteAgent.customHelp.api.url.body",
                defaultValue: "Paste the base URL this device can reach. Conduck adds /v1/… for you."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            codeLine("https://my-server.tail1234.ts.net:8000")

            subLabel(LocalizedStringResource(
                "settings.remoteAgent.customHelp.api.token.label",
                defaultValue: "Bearer token"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            bodyText(LocalizedStringResource(
                "settings.remoteAgent.customHelp.api.token.body",
                defaultValue: "Use the token from your server or proxy. Turn off “Requires a bearer token” only if your server runs without one on a private network."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))

            troubleshooting
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassCardBackground()
    }

    /// A Host rejection can look like an authentication failure. Only some
    /// proxies can rewrite the header, and only some servers require it.
    private var troubleshooting: some View {
        DisclosureGroup(isExpanded: $showsTroubleshooting) {
            VStack(alignment: .leading, spacing: 10) {
                bodyText(LocalizedStringResource(
                    "settings.remoteAgent.customHelp.api.url.portNote.v2",
                    defaultValue: "A local HTTP port like Ollama’s 11434 may only work on the server itself. If you use a proxy, enter its HTTPS address."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                bodyText(LocalizedStringResource(
                    "settings.remoteAgent.customHelp.api.host",
                    defaultValue: "Some servers reject a public name in the Host header. Your proxy may need to replace it with the local name."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                bodyText(LocalizedStringResource(
                    "settings.remoteAgent.customHelp.api.checkChat",
                    defaultValue: "Conduck tests the connection, authentication and model list. To test chat too, run these commands on your server."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                codeLine(Constants.conduckConnectDownloadCommand)
                codeLine("bash conduck-connect.sh --check-server")
                bodyText(LocalizedStringResource(
                    "settings.remoteAgent.customHelp.api.checkPassed",
                    defaultValue: "If you see PASS, you can continue setup in the script."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
            .padding(.top, 6)
        } label: {
            Text(LocalizedStringResource(
                "settings.remoteAgent.customHelp.api.troubleshoot",
                defaultValue: "Troubleshoot the connection"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.tint)
                .tappableDisclosureLabel($showsTroubleshooting)
        }
    }

    /// Path 2: the user's AI is not an HTTP server yet → the adapter story.
    /// Same brief, build-guide URL, and contract URL as the guided flow's escape
    /// hatch. The copy CTA gets its own row; the two site links stack vertically
    /// below it — a third item in a horizontal row compresses on compact iPhones.
    private var adapterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            cardHeader(
                systemImage: "laptopcomputer",
                title: LocalizedStringResource(
                    "settings.remoteAgent.customHelp.adapter.header",
                    defaultValue: "My AI isn't a server yet"
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            )
            bodyText(LocalizedStringResource(
                "settings.remoteAgent.customHelp.adapter.body",
                defaultValue: "An adapter lets your AI receive requests from Conduck. Paste these instructions into your coding tool to build one."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))

            Button(action: copyBrief) {
                Label(
                    didCopy
                        ? LocalizedStringResource("gateway.setupCommand.copied", defaultValue: "Copied", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                        : LocalizedStringResource(
                            "settings.remoteAgent.customHelp.adapter.copy",
                            defaultValue: "Copy adapter instructions"
                        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                    systemImage: didCopy ? "checkmark" : "doc.on.doc"
                )
                .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("settings.remoteAgent.customHelp.copyBrief")
            .padding(.top, 4)

            VStack(alignment: .leading, spacing: 8) {
                docLink(
                    LocalizedStringResource(
                        "settings.remoteAgent.customHelp.adapter.guide",
                        defaultValue: "See how it works"
                    , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                    urlString: Constants.adapterBuildGuideURL
                )
                docLink(
                    LocalizedStringResource(
                        "settings.remoteAgent.customHelp.adapter.contract",
                        defaultValue: "Read the adapter contract"
                    , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                    urlString: Constants.adapterContractURL
                )
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassCardBackground()
    }

    /// One outbound documentation link (title + external-arrow glyph), shared by
    /// the adapter card's build-guide and contract rows.
    private func docLink(_ title: LocalizedStringResource, urlString: String) -> some View {
        Group {
            if let url = URL(string: urlString) {
                Link(destination: url) {
                    HStack(spacing: 4) {
                        Text(title)
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
                }
                .pointerLink()
            }
        }
    }

    // MARK: - Row primitives (mirror `GatewayCredentialHelpSheet`)

    private func cardHeader(systemImage: String, title: LocalizedStringResource) -> some View {
        Label(title, systemImage: systemImage)
            .font(.subheadline.weight(.semibold))
            .labelStyle(AccentGlyphActionLabelStyle())
    }

    private func subLabel(_ text: LocalizedStringResource) -> some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(AppColors.textPrimary)
            .padding(.top, 4)
    }

    private func bodyText(_ text: LocalizedStringResource) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(AppColors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Wrap long commands visually while preserving each line for copying.
    private func codeLine(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(AppColors.textPrimary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AppColors.cardBackgroundElevated)
            )
    }

    // MARK: - Clipboard

    /// Copy the SHARED adapter brief (single source: `GatewayAdapterBriefView`)
    /// with the same 2-second "Copied" confirmation as its other call sites.
    private func copyBrief() {
        let text = GatewayAdapterBriefView.clipboardBrief
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        withAnimation { didCopy = true }
        Task {
            try? await Task.sleep(for: .seconds(2))
            await MainActor.run { withAnimation { didCopy = false } }
        }
    }
}

#Preview {
    CustomGatewayHelpSheet()
}
