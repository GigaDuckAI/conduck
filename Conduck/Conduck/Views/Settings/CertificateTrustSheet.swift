// SPDX-License-Identifier: Apache-2.0

// Conduck
// CertificateTrustSheet.swift
//
// The ONE place the optional certificate pin is edited — opened from the
// "Server certificate" row in the gateway editor and the file-transfer page.
// The row itself only shows a plain-language value (Automatic / Pinned on this
// device); everything jargon-bearing (the fingerprint, "SPKI SHA-256") is
// quarantined in here so the main form never has to explain pinning inline.
//
// A pin only ever TIGHTENS: Conduck refuses any certificate this device
// doesn't already trust, and an SPKI fingerprint also requires a matching
// public key. It can never make an untrusted server acceptable — so this
// sheet has no "trust it anyway", and both servers' copy is identical (the
// gateway and the file server are the same decision).
//
// STAGING ONLY: the fingerprint binding writes through to the caller's editor
// buffer (which marks the form dirty and retracts any live verdict); nothing
// here persists. The host editor's Save — gateway editor and file-transfer
// page alike — is the single commit point.
//
// Fingerprints are public values (a hash of the server's public key), so
// displaying one is not a secret leak — unlike tokens, which never enter here.

import SwiftUI

struct CertificateTrustSheet: View {
    /// Write-through to the caller's staged fingerprint buffer. Empty = Automatic.
    @Binding var fingerprint: String

    @Environment(\.dismiss) private var dismiss

    private var hasFingerprint: Bool {
        !fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(LocalizedStringResource(
                    "settings.certTrust.title",
                    defaultValue: "Server certificate"
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .font(.headline)
                    .foregroundStyle(AppColors.textPrimary)

                statusText

                manualSection

                HStack {
                    if hasFingerprint {
                        Button {
                            fingerprint = ""
                        } label: {
                            Text(LocalizedStringResource(
                                "settings.certTrust.useAutomatic",
                                defaultValue: "Clear fingerprint"
                            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .buttonStyle(.bordered)
                    }

                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Text(LocalizedStringResource(
                            "settings.certTrust.done",
                            defaultValue: "Done"
                        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .fontWeight(.semibold)
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .layoutPriority(1)
                }
                #if os(iOS)
                .controlSize(.large)
                #endif
            }
            .padding(20)
        }
        // App-wide rule: a scroll container hosting a text field must offer
        // drag-to-dismiss, or the keyboard traps the sheet on iOS.
        .scrollDismissesKeyboard(.interactively)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 380)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    // MARK: - Status (plain-language, mirrors the row's value)

    @ViewBuilder
    private var statusText: some View {
        if hasFingerprint {
            Text(LocalizedStringResource(
                "settings.certTrust.status.pinned",
                defaultValue: "After you save, this device will also require a matching public key."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.subheadline)
                .foregroundStyle(AppColors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(LocalizedStringResource(
                "settings.certTrust.status.automatic",
                defaultValue: "Leave this blank to use your device’s standard certificate checks."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.subheadline)
                .foregroundStyle(AppColors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Manual pin (the only surface where the jargon lives)

    private var manualSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LocalizedStringResource(
                "settings.certTrust.manual.label",
                defaultValue: "Public key fingerprint (SPKI SHA-256)"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppColors.textSecondary)
            TextField(
                String(localized: "settings.certTrust.manual.prompt", defaultValue: "64 hex characters", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                text: $fingerprint
            )
                .font(.system(.callout, design: .monospaced))
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.asciiCapable)
                #endif
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
            Text(LocalizedStringResource(
                "settings.certTrust.manual.helper.v2",
                defaultValue: "Optional. Paste the fingerprint from your server. Your device must still trust the certificate."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.caption)
                .foregroundStyle(AppColors.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
