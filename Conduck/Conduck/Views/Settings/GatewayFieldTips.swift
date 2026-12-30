// SPDX-License-Identifier: Apache-2.0

// Conduck
// GatewayFieldTips.swift
//
// Single source of truth for every `InfoTipButton`'s popover copy — the gateway
// editor's field tips, the file-transfer rows, and the guided flow's one
// concept tip. Mirrors `GatewayGroupCopy`: a pure `enum` of constants, shared
// iOS + macOS, so the two shells can't drift and a copy change lands in one
// place.
//
// Register: plain, warm, concrete. A tip says what the thing IS and what Conduck
// does with it — never restates the label, never leads with jargon, never assumes
// the reader has run a server before. Where a row is a security decision (the
// token, the pin) the tip says where the value lives and what leaves the device.

import SwiftUI

enum GatewayFieldTips {

    /// Gateway URL — the address of the server the user runs.
    static var url: GatewayFieldTip { GatewayFieldTip(
        symbol: "link",
        accessibilityLabel: LocalizedStringResource(
            "settings.remoteAgent.tip.url.a11y",
            defaultValue: "About Gateway URL"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "settings.remoteAgent.tip.url.title",
            defaultValue: "Gateway URL"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "settings.remoteAgent.tip.url.message",
            defaultValue: "Conduck sends your messages directly to this server. Use HTTPS. Unencrypted HTTP is limited to local addresses such as 192.168.1.10 or studio.local."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    /// Bearer token — the self-hosted lanes' password. ONE tip for all three of them
    /// (OpenClaw · Hermes · custom), so it may only assert what is true of all three:
    /// what the value IS and what Conduck does with it.
    ///
    /// It deliberately says NOTHING about where the user's own token came from —
    /// that answer is lane-specific (OpenClaw generates one at install; Hermes and a
    /// custom server expect one the user invents), and a tip that generalizes it is
    /// wrong on two lanes out of three. PROVENANCE is `GatewayCredentialHelpSheet`'s
    /// whole job, answered per lane from `GatewayCredentialSource`. Nor does this
    /// point at that sheet's button: the button is visible in the same section and
    /// says what it does, and a custom gateway has no button to point at.
    static var bearerToken: GatewayFieldTip { GatewayFieldTip(
        symbol: "key.fill",
        accessibilityLabel: LocalizedStringResource(
            "settings.remoteAgent.tip.bearerToken.a11y",
            defaultValue: "About Bearer token"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "settings.remoteAgent.tip.bearerToken.title",
            defaultValue: "Bearer token"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "settings.remoteAgent.tip.bearerToken.message",
            defaultValue: "A password your gateway checks before it will answer, so only your devices can reach your AI. Conduck keeps it in the Keychain and sends it to your gateway and nowhere else."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    /// API key — the hosted lane (OpenRouter): a vendor-issued credential.
    static var apiKey: GatewayFieldTip { GatewayFieldTip(
        symbol: "key.horizontal.fill",
        accessibilityLabel: LocalizedStringResource(
            "settings.remoteAgent.tip.apiKey.a11y",
            defaultValue: "About API key"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "settings.remoteAgent.tip.apiKey.title",
            defaultValue: "API key"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "settings.remoteAgent.tip.apiKey.message",
            defaultValue: "The key from your OpenRouter account — it identifies you and it's what gets billed. Conduck keeps it in the Keychain and sends it only to OpenRouter. Create one on the OpenRouter site, then paste it here."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    /// The bearer/keyless toggle — the one row where turning something OFF has a
    /// security consequence, so the tip names it.
    static var requiresToken: GatewayFieldTip { GatewayFieldTip(
        symbol: "lock.open.fill",
        accessibilityLabel: LocalizedStringResource(
            "settings.remoteAgent.tip.requiresToken.a11y",
            defaultValue: "About Requires a bearer token"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "settings.remoteAgent.tip.requiresToken.title",
            defaultValue: "Requires a bearer token"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "settings.remoteAgent.tip.requiresToken.message",
            defaultValue: "Leave this on unless your gateway is deliberately set up without a password. Off means Conduck sends no password at all — anyone who can reach the address can use your AI. That's only safe on a private network like Tailscale or your own LAN."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    /// Default for new chats — the one tip that annotates a SECTION rather than a
    /// field, because the thing needing explanation is the relationship between
    /// this setting and the sticky last-used gateway, not the row's value.
    ///
    /// Shortcuts can start a chat without a picker on every platform that
    /// displays this tip. A device-specific trigger would mislead Mac and iPad
    /// users, and the other surfaces may offer their own destination choice.
    static var defaultForNewChats: GatewayFieldTip { GatewayFieldTip(
        symbol: "clock.arrow.circlepath",
        accessibilityLabel: LocalizedStringResource(
            "settings.personalAI.tip.newChats.a11y",
            defaultValue: "About New chats use"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "settings.personalAI.tip.newChats.title",
            defaultValue: "Where new chats start"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "settings.personalAI.tip.newChats.message",
            defaultValue: "New chats in Conduck use this gateway until you switch. Shortcuts still start new chats here."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    static var earlySpeech: LocalizedStringResource {
        LocalizedStringResource("settings.streaming.speech", defaultValue: "Start speaking early",
                                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    static var completeRepliesOnly: LocalizedStringResource {
        LocalizedStringResource(
            "settings.streaming.completeOnly",
            defaultValue: "Live replies are off for gateways set to “Complete replies only” in Personal AI.",
            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    static var streamReplies: GatewayFieldTip {
        #if os(macOS)
        let message = LocalizedStringResource(
            "settings.personalAI.tip.streamReplies.message.mac",
            defaultValue: "Read replies as they arrive in Chats and Work. This switch sets the default for this Mac. Choose By gateway to change it for individual servers. Quitting Conduck or putting your Mac to sleep can interrupt a live reply.",
            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        #else
        let message = LocalizedStringResource(
            "settings.personalAI.tip.streamReplies.message.ios",
            defaultValue: "Read replies as they arrive in Chats and Work. This switch sets the default for this device. Choose By gateway to change it for individual servers. Switching apps or locking the screen can interrupt a live reply.",
            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        #endif
        return GatewayFieldTip(
            symbol: "text.bubble",
            accessibilityLabel: LocalizedStringResource(
                "settings.personalAI.tip.streamReplies.a11y", defaultValue: "About streaming replies",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
            title: LocalizedStringResource(
                "settings.personalAI.streamReplies.label", defaultValue: "Stream replies",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
            message: message
        )
    }

    /// Model — which brain answers. Self-hosted lanes never see this row.
    static var model: GatewayFieldTip { GatewayFieldTip(
        symbol: "cpu",
        accessibilityLabel: LocalizedStringResource(
            "settings.remoteAgent.tip.model.a11y",
            defaultValue: "About Model"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "settings.remoteAgent.tip.model.title",
            defaultValue: "Model"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "settings.remoteAgent.tip.model.message.v3",
            defaultValue: "Which AI answers you — the exact name your gateway or provider knows it by, such as “llama3”. The connection test fills in the choices it can see."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    /// Image history — a cost/latency lever, so the tip is framed in money and speed.
    static var imageHistory: GatewayFieldTip { GatewayFieldTip(
        symbol: "photo.stack",
        accessibilityLabel: LocalizedStringResource(
            "settings.remoteAgent.tip.imageHistory.a11y",
            defaultValue: "About Image history"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "settings.remoteAgent.tip.imageHistory.title",
            defaultValue: "Image history"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "settings.remoteAgent.tip.imageHistory.message",
            defaultValue: "How many of the pictures you've already sent get re-sent with each new message, so the AI can still see them. More images means it remembers more, but every turn gets slower and costs more. Older pictures beyond the limit are still referred to by name."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    // MARK: - File transfer
    //
    // The two rows in `FileTransferSetupContent`. Keys carry the `fileTransfer.`
    // prefix, not `settings.remoteAgent.` — that section localizes everything under
    // it (and the tips live here only so all field-tip copy has ONE home).

    /// Server password — the credential Conduck mints for the file server. The helper
    /// sentence under the field says HOW to hand it over; the tip says what it IS,
    /// where it lives, and what leaves the device (the register this file sets for
    /// any security value).
    static var fileServerPassword: GatewayFieldTip { GatewayFieldTip(
        symbol: "key.horizontal.fill",
        accessibilityLabel: LocalizedStringResource(
            "fileTransfer.tip.credential.a11y",
            defaultValue: "About Server password"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "fileTransfer.tip.credential.title",
            defaultValue: "Server password"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "fileTransfer.tip.credential.message",
            defaultValue: "Conduck creates a password for the “conduck” account, stores it in Keychain and sends it only to your file server. Set the same password on the server."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    /// File-server URL — the CONCEPT gap, not the format gap. The footer already says
    /// what to paste; the question a first-time reader actually has is why a second
    /// server exists at all.
    static var fileServerURL: GatewayFieldTip { GatewayFieldTip(
        symbol: "externaldrive.fill",
        accessibilityLabel: LocalizedStringResource(
            "fileTransfer.tip.url.a11y",
            defaultValue: "About File-server URL"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "fileTransfer.tip.url.title",
            defaultValue: "File-server URL"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "fileTransfer.tip.url.message",
            defaultValue: "Conduck uploads files directly to this WebDAV address so your agent can open them. It’s separate from your gateway’s chat address."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    // MARK: - Guided setup
    //
    // The custom lane's readiness step. Not an editor field — the one place in the
    // guided flow where a word the screen can't avoid ("server") needs a definition,
    // and the tip is what keeps that definition OFF the screen: the step sorts two
    // answers, and a paragraph explaining the premise pushes them under the fold.
    // Keys carry the `gatewaySetup.readiness.` prefix of the step that shows it; it
    // lives here so all tip copy has ONE home.

    /// What "a server" means, for someone who has never run one. Says the two
    /// requirements the app actually enforces — the OpenAI-compatible chat API, and
    /// https — but pairs each with the reason it isn't a wall: the API is what AI
    /// servers already speak, and the setup step can supply the https.
    ///
    /// Deliberately names no products: the answer cards below it carry Ollama and
    /// LM Studio, at the point the choice is made. The tip owns the RULE, the cards
    /// own the EXAMPLES.
    static var runningAsServer: GatewayFieldTip { GatewayFieldTip(
        symbol: "server.rack",
        accessibilityLabel: LocalizedStringResource(
            "gatewaySetup.readiness.tip.server.a11y",
            defaultValue: "About running as a server"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "gatewaySetup.readiness.tip.server.title",
            defaultValue: "Running as a server"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "gatewaySetup.readiness.tip.server.message",
            defaultValue: "A program that stays on and answers requests at a web address — not something you start, use, and close when you're done. It has to speak the OpenAI-compatible chat API, which is what most AI servers already use. Conduck only connects over https, and the setup step can put that in front of your server for you."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }

    // MARK: - Shared

    /// Server certificate — ONE tip for both trust rows (gateway Connection +
    /// file server), so it only says what is true of both: what the row decides
    /// and what each value means. The jargon (fingerprint, SPKI) stays
    /// quarantined in `CertificateTrustSheet`.
    static var serverCertificate: GatewayFieldTip { GatewayFieldTip(
        symbol: "checkmark.shield",
        accessibilityLabel: LocalizedStringResource(
            "settings.remoteAgent.tip.serverCertificate.a11y",
            defaultValue: "About Server certificate"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        title: LocalizedStringResource(
            "settings.remoteAgent.tip.serverCertificate.title",
            defaultValue: "Server certificate"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
        message: LocalizedStringResource(
            "settings.remoteAgent.tip.serverCertificate.message.v2",
            defaultValue: "Automatic uses your device’s standard HTTPS certificate checks. Pinning also requires a matching public key. Your device must still trust the certificate."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    ) }
}
