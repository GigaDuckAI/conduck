// SPDX-License-Identifier: Apache-2.0

// Conduck
// PairingExportSheet.swift
//
// The INVERSE of `PairingImportSheet`: an already-paired device RE-SHOWS its
// `conduck-setup:v1` code (QR + paste string) so a NEW device (e.g. an Android
// phone with a byte-compatible importer) can scan it without re-running
// `conduck-connect` on the server. The code is built by `PairingPayloadExport`
// from the ref's stored config; this sheet only reveals it — behind a step-up
// auth gate, with aggressive auto-blanking.
//
// Deliberately called a SETUP CODE (a reusable password), never a "link" or a
// "single-use" / "expiring" code. Copies keep working until the credentials
// change on the server. Keyless gateways have no token to include.
//
// PRIVACY (non-negotiable, docs/ai-context/spec.md): the code embeds the gateway
// token + file-server credential. It is NEVER logged, and it lives in memory
// ONLY while revealed — cleared on auto-hide (~60 s), on resign-active /
// background, on screen capture (iOS), and on dismiss. Nothing is written to
// disk; no analytics. The QR + paste string are `.privacySensitive()` so the
// system redacts them in app-switcher snapshots.
//
// Cross-platform (iOS + macOS): one shared SwiftUI impl. macOS relies on the
// auth gate + auto-hide (no reliable screen-capture API); iOS adds
// `UIScreen.isCaptured` blanking. Face ID needs `NSFaceIDUsageDescription`
// (Conduck/Info.plist).

import SwiftUI
import LocalAuthentication
import CoreImage
import CoreImage.CIFilterBuiltins
#if canImport(UIKit)
import UIKit
#endif

struct PairingExportSheet: View {
    @Bindable var viewModel: SettingsViewModel
    let ref: RemoteAgentRef

    // MARK: - Phase

    private enum Phase: Equatable {
        /// Step-up auth prompt in flight (or about to start).
        case authenticating
        /// The device has no passcode/biometrics — confirm before revealing.
        case noLockConfirm
        /// QR + code visible.
        case revealed
        /// Hidden — an explicit tap re-authenticates and re-reveals.
        case locked(LockReason)
    }

    private enum LockReason: Equatable {
        case expired          // ~60 s auto-hide
        case backgrounded     // app resigned active
        case authFailed       // biometric / passcode failed or cancelled
        case couldNotPrepare  // building the code failed (token unreadable, …)
    }

    @State private var phase: Phase = .authenticating

    /// The setup code — held ONLY while revealed; cleared on every lock/dismiss.
    /// Never logged, never persisted.
    @State private var setupCode: String?
    @State private var qrImage: CGImage?

    /// The preflight verdict, once it lands — `nil` until then, and `nil` for a
    /// gateway that answered. Holding the VERDICT rather than a bool is what lets
    /// a refused certificate say so; a bool could only ever mean "something".
    @State private var preflightWarning: PairingExportPreflight?
    @State private var showsTextCode = false
    @State private var showsRecovery = false
    @State private var copied = false
    @State private var prepareFailure: PairingExportFailure?
    @State private var autoHideTask: Task<Void, Never>?

    /// The in-flight auth + reveal Task. Held so a backgrounding can CANCEL it:
    /// otherwise an auth started before the app leaves the screen could commit
    /// `setupCode` / `phase = .revealed` while backgrounded and re-surface the
    /// code with no re-auth. Cancelled + nilled by `lock` / `blankEverything`.
    @State private var revealTask: Task<Void, Never>?

    /// Drives the no-lock confirmation alert. A DEDICATED flag, not a
    /// `phase`-derived binding: `reveal()` flips `phase` asynchronously, so a
    /// binding keyed on `phase == .noLockConfirm` would still read true when the
    /// alert closes on confirm and wrongly dismiss the whole sheet.
    @State private var showingNoLockAlert = false

    #if os(iOS)
    /// Screen is being recorded / mirrored — blank the sensitive content while true.
    @State private var screenCaptured = false

    /// Whether any connected window scene's screen is being captured / mirrored.
    /// Scans the connected scenes rather than the iOS-26-deprecated `UIScreen.main`.
    private static func anyScreenCaptured() -> Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains { $0.screen.isCaptured }
    }
    #endif

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    /// Auto-hide window — long enough to scan from another device, short enough
    /// that a walked-away-from screen doesn't sit exposed.
    private static let autoHideSeconds: UInt64 = 60

    // MARK: - Body

    var body: some View {
        NavigationStack {
            // `PlatformSettingsForm`: ONE section tree, rendered as hand-drawn
            // `SettingsCard`s on macOS (where it also supplies the scroll
            // surface and the window gutter a `Form` gives for free) and as the
            // grouped `Form` everywhere else. Every row below
            // therefore carries its own inset via a `SettingsCard` row
            // primitive, because the card adds none.
            PlatformSettingsForm {
                switch phase {
                case .authenticating:
                    authenticatingSection
                case .noLockConfirm:
                    preparingPlaceholderSection
                case .revealed:
                    revealedSections
                case .locked(let reason):
                    lockedSection(reason)
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle(Text(LocalizedStringResource(
                "settings.pairing.export.title",
                defaultValue: "Gateway setup code"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() } label: {
                        Text(LocalizedStringResource("settings.editor.cancel", defaultValue: "Cancel", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    }
                }
            }
            .alert(
                Text(LocalizedStringResource(
                    "settings.pairing.export.noLock.title",
                    defaultValue: "This device has no lock"
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)),
                isPresented: $showingNoLockAlert
            ) {
                Button(role: .destructive) {
                    revealTask = Task { await reveal() }
                } label: {
                    Text(LocalizedStringResource(
                        "settings.pairing.export.noLock.confirm",
                        defaultValue: "Show code anyway"
                    , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
                Button(role: .cancel) { dismiss() } label: {
                    Text(LocalizedStringResource("settings.editor.cancel", defaultValue: "Cancel", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
            } message: {
                Text(LocalizedStringResource(
                    "settings.pairing.export.noLock.message",
                    defaultValue: "Anyone holding this device can reveal the setup code and gain full access to your gateway. Set a device passcode to protect it."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
        .onAppear { beginReveal() }
        .onDisappear { blankEverything() }
        .onChange(of: scenePhase) { _, newPhase in
            // Two distinct signals, deliberately handled differently:
            //
            // 1. A REVEALED screen blanks on ANY non-active phase (.inactive
            //    included). The biometric overlay itself flips scenePhase to
            //    .inactive during auth, so this is tolerant of .inactive: while
            //    revealed we'd rather over-blank than expose a walked-away screen.
            // 2. A real DEPARTURE from the app always passes through .background
            //    (the Face ID overlay only ever reaches .inactive, never
            //    .background). So on .background we lock REGARDLESS of phase —
            //    including .authenticating / .noLockConfirm — to slam shut an
            //    auth-in-flight or a pending no-lock bypass alert that could
            //    otherwise commit a reveal while the app is backgrounded. The
            //    only exception is an already-locked screen (nothing to close).
            if newPhase == .background {
                if case .locked = phase { return }
                showingNoLockAlert = false   // a pending bypass alert must not survive
                lock(.backgrounded)
            } else if newPhase != .active, case .revealed = phase {
                lock(.backgrounded)
            }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
            screenCaptured = Self.anyScreenCaptured()
        }
        #endif
    }

    // MARK: - Sections

    private var authenticatingSection: some View {
        Section {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(LocalizedStringResource(
                    "settings.pairing.export.authenticating",
                    defaultValue: "Confirming it's you…"
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .font(.subheadline)
                    .foregroundStyle(AppColors.textSecondary)
            }
            .padding(.vertical, 4)
            .settingsCardPassiveRow()
        }
    }

    /// Neutral placeholder shown behind the no-lock confirmation alert.
    private var preparingPlaceholderSection: some View {
        Section {
            Text(LocalizedStringResource(
                "settings.pairing.export.preparing",
                defaultValue: "Preparing your setup code…"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.subheadline)
                .foregroundStyle(AppColors.textSecondary)
                .padding(.vertical, 4)
                .settingsCardPassiveRow()
        }
    }

    @ViewBuilder
    private var revealedSections: some View {
        warningSection
        if let preflightWarning {
            preflightWarningSection(preflightWarning)
        }
        qrSection
        textCodeSection
    }

    /// State what the code can expose and how long a copy works BEFORE the QR.
    /// Only the steps for recovering from a loss need an extra tap.
    private var warningSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text(LocalizedStringResource(
                        "settings.pairing.export.warning.title",
                        defaultValue: "Treat this code like a password"
                    , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "key.horizontal.fill")
                        .foregroundStyle(AppColors.brandAmber)
                }
                .font(.subheadline.weight(.semibold))
                Text(LocalizedStringResource(
                    "settings.pairing.export.warning",
                    defaultValue: "This code can include your gateway token and file server password. Anyone with a photo or copy can reuse them for full access until you change them on the server."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .font(.footnote)
                    .foregroundStyle(AppColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup(isExpanded: $showsRecovery) {
                    Text(LocalizedStringResource(
                        "settings.pairing.export.warning.recovery",
                        defaultValue: "Change any gateway token and file server password on the server. Then pair your remaining devices again."
                    , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.footnote)
                        .foregroundStyle(AppColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                } label: {
                    Text(LocalizedStringResource(
                        "settings.pairing.export.warning.help",
                        defaultValue: "Lost a device or shared the code?"
                    , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.tint)
                        .tappableDisclosureLabel($showsRecovery)
                }
            }
            .padding(.vertical, 4)
            .settingsCardPassiveRow()
        } header: {
            Text(String(
                format: String(localized: "settings.pairing.export.forGateway",
                               defaultValue: "For %@", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                viewModel.displayName(for: ref)
            ))
        }
    }

    /// Soft, NON-blocking preflight warning. Each verdict gets its own text:
    /// "didn't answer" can be this device's own connection and can clear by
    /// itself; an untrusted certificate will meet every device that scans this
    /// code and only a server-side change fixes it; a pin mismatch means the
    /// system trusted the chain and the key under it still disagreed, which is
    /// what an intercepted connection looks like; an unpinnable key means the
    /// chain was trusted and the digest simply could not be computed, so nothing
    /// is wrong with the server at all. One shared text would send a user hunting
    /// their Wi-Fi for a problem their gateway owns.
    private func preflightWarningSection(_ verdict: PairingExportPreflight) -> some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isCertificateVerdict(verdict)
                      ? "lock.trianglebadge.exclamationmark"
                      : "wifi.exclamationmark")
                    .font(.subheadline)
                    .foregroundStyle(AppColors.warning)
                    .accessibilityHidden(true)
                Text(preflightWarningText(verdict))
                    .font(.footnote)
                    .foregroundStyle(AppColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
            .settingsCardPassiveRow()
            // The amber wash the `.listRowBackground` below paints on the other
            // platforms. A `SettingsCard` row is not a `List` row, so that
            // modifier reaches nothing on macOS; the passive row above has
            // already claimed the card's full bleed, so a `.background` here
            // tints exactly the same band.
            #if os(macOS)
            .background(AppColors.warning.opacity(0.10))
            #endif
        }
        .listRowBackground(AppColors.warning.opacity(0.10))
    }

    /// All three certificate verdicts wear the lock glyph: none is a connectivity
    /// problem, and a Wi-Fi badge would send the user to their router.
    private func isCertificateVerdict(_ verdict: PairingExportPreflight) -> Bool {
        verdict == .certificateNotTrusted
            || verdict == .certificateMismatch
            || verdict == .certificateKeyUnpinnable
    }

    /// All three certificate arms open with `CertificateTrustCopy` VERBATIM — the same
    /// refusal every other surface renders — then add only what is specific to a
    /// setup code. Never says the code "may not work yet"; nothing about scanning
    /// it later makes a refused certificate acceptable.
    private func preflightWarningText(_ verdict: PairingExportPreflight) -> String {
        switch verdict {
        case .certificateNotTrusted:
            let consequence = String(
                localized: "settings.pairing.export.preflightWarning.certUntrusted",
                defaultValue: "Every device that scans this code will refuse the same certificate. You can still show it."
            , bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            return "\(CertificateTrustCopy.untrustedRefusalWithRemedy) \(consequence)"
        case .certificateMismatch:
            // No "you can still show it" tail. On an untrusted chain the code
            // itself is fine and the server is the problem; here the warning IS
            // the message, and inviting the user onward past a possible
            // interception is the one thing this arm must not do.
            return CertificateTrustCopy.pinMismatchRefusalWithRemedy
        case .certificateKeyUnpinnable:
            // No consequence tail either, and for the opposite reason to the
            // untrusted arm: the pin lives in THIS device's settings, not in the
            // code, so a device that scans it meets no such problem. The shared
            // remedy already says the certificate is fine.
            return CertificateTrustCopy.keyUnpinnableRefusalWithRemedy
        case .unreachable, .reachable:
            // `.reachable` never arrives — the section only mounts on a warning.
            // Grouped anyway so the switch stays exhaustive without a `default:`,
            // which would silently give a future verdict the wrong words.
            return String(
                localized: "settings.pairing.export.preflightWarning",
                defaultValue: "Your gateway didn't answer just now, so this code may not work yet — your device may simply be offline. You can still show it."
            , bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }

    private var qrSection: some View {
        Section {
            VStack(spacing: 12) {
                qrContent
                Text(LocalizedStringResource(
                    "pairing.export.instructions.addConnection",
                    defaultValue: "On the new device, open Settings → Personal AI, then Guided Setup or Add connection. Choose Connect a server → Use a setup code. In older versions, choose your server type → I already have a code."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .font(.caption)
                    .foregroundStyle(AppColors.textTertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            // Passive content, so inset and height floor but no wash — the QR
            // plate is a thing to scan, not a thing to click. On macOS it sits
            // on the card's own fill: `.listRowBackground` below is a `List`
            // modifier and a `SettingsCard` row is not a `List` row, and the QR
            // carries its own white quiet-zone plate anyway.
            .settingsCardPassiveRow()
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder
    private var qrContent: some View {
        #if os(iOS)
        if screenCaptured {
            capturedPlaceholder
        } else {
            qrImageView
        }
        #else
        qrImageView
        #endif
    }

    @ViewBuilder
    private var qrImageView: some View {
        if let qrImage {
            Image(decorative: qrImage, scale: 1.0)
                .interpolation(.none)   // crisp module edges when scaled
                .resizable()
                .aspectRatio(1, contentMode: .fit)
                .frame(width: 240, height: 240)
                .padding(16)            // white quiet zone around the modules
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .privacySensitive()
                .accessibilityLabel(Text(LocalizedStringResource(
                    "settings.pairing.export.qr.a11y",
                    defaultValue: "Gateway setup QR code"
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
        } else {
            ProgressView()
                .frame(width: 240, height: 240)
        }
    }

    #if os(iOS)
    private var capturedPlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "eye.slash")
                .font(.title2)
                .foregroundStyle(AppColors.textTertiary)
            Text(LocalizedStringResource(
                "settings.pairing.export.captured",
                defaultValue: "Hidden while your screen is being recorded."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.caption)
                .foregroundStyle(AppColors.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(width: 240, height: 240)
        .padding(16)
        .background(AppColors.backgroundSecondary)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    #endif

    /// Separately-gated paste-string reveal (the Mac import path) + copy.
    @ViewBuilder
    private var textCodeSection: some View {
        Section {
            if showsTextCode, let setupCode {
                #if os(iOS)
                if screenCaptured {
                    Text(LocalizedStringResource(
                        "settings.pairing.export.captured",
                        defaultValue: "Hidden while your screen is being recorded."
                    , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.caption)
                        .foregroundStyle(AppColors.textTertiary)
                } else {
                    textCodeBody(setupCode)
                }
                #else
                textCodeBody(setupCode)
                #endif
            } else {
                Button {
                    showsTextCode = true
                } label: {
                    Label(
                        LocalizedStringResource(
                            "settings.pairing.export.showText",
                            defaultValue: "Show text code"
                        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                        systemImage: "text.alignleft"
                    )
                    .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                // Passive rather than a card row BUTTON: the reveal control is a
                // bordered pill whose own border is the affordance, and
                // promoting it to a full-bleed row would arm a secret reveal
                // anywhere in the band, including the empty space beside it.
                .settingsCardPassiveRow()
            }
        } footer: {
            Text(LocalizedStringResource(
                "settings.pairing.export.textFooter",
                defaultValue: "Paste this into Conduck on a Mac, or on any device where scanning won't work."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }

    private func textCodeBody(_ code: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(code)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(AppColors.textSecondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .privacySensitive()
            Button {
                Pasteboard.copySensitive(code)
                copied = true
            } label: {
                Label(
                    copied
                        ? LocalizedStringResource("settings.pairing.export.copied", defaultValue: "Copied", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                        : LocalizedStringResource("settings.pairing.export.copy", defaultValue: "Copy code", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                    systemImage: copied ? "checkmark" : "doc.on.doc"
                )
                .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 4)
        // The code block and its Copy pill are two independent things to look at
        // and act on, so the row carries the card's inset and height floor and
        // no wash.
        .settingsCardPassiveRow()
    }

    private func lockedSection(_ reason: LockReason) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(AppColors.textSecondary)
                    Text(lockedTitle(reason))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppColors.textPrimary)
                }
                Text(lockedMessage(reason))
                    .font(.footnote)
                    .foregroundStyle(AppColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    beginReveal()
                } label: {
                    Label(
                        LocalizedStringResource(
                            "settings.pairing.export.showAgain",
                            defaultValue: "Show code"
                        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                        systemImage: "qrcode"
                    )
                    .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(AppColors.brandAmber)
            }
            .padding(.vertical, 4)
            // A title, an explanation and a prominent re-reveal pill: the row is
            // a block to read, not one target to hit, so it takes the inset and
            // the height floor without a wash.
            .settingsCardPassiveRow()
        }
    }

    private func lockedTitle(_ reason: LockReason) -> LocalizedStringResource {
        switch reason {
        case .couldNotPrepare:
            return LocalizedStringResource(
                "settings.pairing.export.couldNotPrepare.title",
                defaultValue: "Couldn't prepare the code"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        default:
            return LocalizedStringResource(
                "settings.pairing.export.hidden.title",
                defaultValue: "Code hidden"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }

    private func lockedMessage(_ reason: LockReason) -> LocalizedStringResource {
        switch reason {
        case .expired:
            return LocalizedStringResource(
                "settings.pairing.export.hidden.expired",
                defaultValue: "The code was hidden for safety. Show it again when you're ready to scan."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .backgrounded:
            return LocalizedStringResource(
                "settings.pairing.export.hidden.backgrounded",
                defaultValue: "The code was hidden when Conduck left the screen. Show it again to keep scanning."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .authFailed:
            return LocalizedStringResource(
                "settings.pairing.export.hidden.authFailed",
                defaultValue: "Conduck couldn't confirm it's you. Try again to reveal the code."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .couldNotPrepare:
            return prepareFailure == .tokenUnavailable
                ? LocalizedStringResource(
                    "settings.pairing.export.couldNotPrepare.token",
                    defaultValue: "Conduck couldn't read this gateway's token — unlock your device and try again, or re-enter the token in the gateway's settings."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                : LocalizedStringResource(
                    "settings.pairing.export.couldNotPrepare.generic",
                    defaultValue: "Conduck couldn't build a setup code for this gateway. Check it's fully configured, then try again."
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }

    // MARK: - Reveal flow

    /// Fresh `LAContext` per reveal (no caching). If the device genuinely has no
    /// passcode set, route to the no-lock confirmation alert instead of failing
    /// shut. Any OTHER inability to evaluate (system failure, managed
    /// restriction) must NOT offer a bypass — it locks with `.authFailed`.
    private func beginReveal() {
        autoHideTask?.cancel()
        autoHideTask = nil
        let context = LAContext()
        var authError: NSError?
        let policy: LAPolicy = .deviceOwnerAuthentication
        if context.canEvaluatePolicy(policy, error: &authError) {
            phase = .authenticating
            let reason = String(localized: "settings.pairing.export.auth.reason",
                                defaultValue: "Reveal your gateway setup code", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            revealTask = Task {
                let ok = await evaluate(context, policy: policy, reason: reason)
                if ok {
                    await reveal()
                } else {
                    lock(.authFailed)
                }
            }
        } else if authError?.domain == LAErrorDomain,
                  authError?.code == LAError.passcodeNotSet.rawValue {
            // ONLY "no passcode configured" earns the bypass path — the device
            // truly has no lock, so a step-up gate is impossible. Never log or
            // interpolate the error (never-log discipline).
            phase = .noLockConfirm
            showingNoLockAlert = true
        } else {
            // Every other reason (system inability, managed restriction, or a
            // nil error) fails CLOSED — do not offer a bypass. `.authFailed`'s
            // copy ("Conduck couldn't confirm it's you. Try again…") fits.
            lock(.authFailed)
        }
    }

    private func evaluate(_ context: LAContext, policy: LAPolicy, reason: String) async -> Bool {
        await withCheckedContinuation { continuation in
            context.evaluatePolicy(policy, localizedReason: reason) { success, _ in
                // Never inspect / log the error — it can name the auth surface but
                // carries no payload; a bare success bool is all we need.
                continuation.resume(returning: success)
            }
        }
    }

    /// Build the code, render the QR, kick off the non-blocking preflight, and
    /// arm the auto-hide.
    private func reveal() async {
        preflightWarning = nil
        showsTextCode = false
        copied = false
        prepareFailure = nil
        #if os(iOS)
        screenCaptured = Self.anyScreenCaptured()
        #endif

        let result = await viewModel.preparePairingExportCode(for: ref)
        // A reveal CANCELLED mid-auth (e.g. the app was backgrounded while the
        // biometric prompt was up) must never mount the code — bail before
        // touching any secret-bearing state.
        guard !Task.isCancelled else { return }
        switch result {
        case .ready(let code):
            setupCode = code
            qrImage = Self.makeQRCode(from: code)
            phase = .revealed
        case .failed(let failure):
            prepareFailure = failure
            lock(.couldNotPrepare)
            return
        }

        // Non-blocking preflight — reveal already happened; the warning appears
        // if the gateway didn't answer. Guard on still-revealed so a late probe
        // can't paint a warning over a hidden/re-locked screen.
        Task {
            let result = await viewModel.preflightPairingExport(for: ref)
            if case .revealed = phase {
                preflightWarning = result == .reachable ? nil : result
            }
        }

        startAutoHide()
    }

    private func startAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = Task {
            try? await Task.sleep(nanoseconds: Self.autoHideSeconds * 1_000_000_000)
            if Task.isCancelled { return }
            lock(.expired)
        }
    }

    /// Clear the secret-bearing state and drop to a locked placeholder that an
    /// explicit tap re-reveals (re-authenticating).
    private func lock(_ reason: LockReason) {
        revealTask?.cancel()
        revealTask = nil
        autoHideTask?.cancel()
        autoHideTask = nil
        setupCode = nil
        qrImage = nil
        showsTextCode = false
        copied = false
        if reason != .couldNotPrepare { prepareFailure = nil }
        phase = .locked(reason)
    }

    /// Dismiss-time teardown: cancel the timer and wipe the code from memory.
    private func blankEverything() {
        revealTask?.cancel()
        revealTask = nil
        autoHideTask?.cancel()
        autoHideTask = nil
        setupCode = nil
        qrImage = nil
    }

    // MARK: - QR generation

    private static let ciContext = CIContext()

    /// Render a `conduck-setup:` string to a crisp black-on-white QR bitmap.
    /// Correction level M; pre-scaled 12× so `.interpolation(.none)` stays sharp
    /// at any display size. Returns nil only if CoreImage can't encode the bytes.
    private static func makeQRCode(from string: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        return ciContext.createCGImage(scaled, from: scaled.extent)
    }
}
