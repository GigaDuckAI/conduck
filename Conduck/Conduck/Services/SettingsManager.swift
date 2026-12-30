// SPDX-License-Identifier: Apache-2.0

// Conduck
// SettingsManager.swift
//
// Settings manager: reads/writes app configuration plus a Keychain
// reader/writer for the active STT preset's API key, with
// `kSecAttrAccessibleAfterFirstUnlock` (Watch ControlWidget cold-launch
// access requires key availability pre-unlock).
//
// API-shape note (preferredLanguage / activePresetID):
// Swift actors can't cleanly expose `var x: T { get set }` cross-actor
// (cross-actor property access can't be both async AND settable). This type
// exposes method pairs instead — implementation follows.
//
// Privacy invariant (load-bearing — see docs/ai-context/spec.md): the API key is NEVER
// logged, printed, or surfaced in error messages. The only consumer of the
// raw key string is the Mistral wire-format request inside `STTClient`.

import Foundation
import CryptoKit
import Security
#if !os(watchOS)
// Speech framework is `@available(watchOS, unavailable)`. Imported only on
// platforms where Apple on-device STT lives — required for the TCC-status
// branch in `presetIDsWithStoredKey()`.
import Speech
#endif

extension Notification.Name {
    /// Local settings windows only. The general settings notification would
    /// also trigger a phone-to-Watch settings broadcast.
    nonisolated static let streamRepliesDidChange = Notification.Name("streamRepliesDidChange")
}

/// On this device an absent choice follows the current master switch. An
/// explicit match with today's default must survive a later change to it.
nonisolated enum StreamRepliesOverride: String, CaseIterable, Sendable {
    case useDeviceDefault, alwaysStream, alwaysComplete
}

/// Fully-resolved configuration for the BYO custom OpenAI-compatible STT
/// endpoint (`STTProvider.customOpenAICompat`). Resolved as a single value in
/// one actor hop inside `SettingsManager.activeSTTSnapshot()` so the foreground
/// transcribe path observes a consistent url / model / auth / pin — never a
/// half-edited combination during a Settings-side change (mirrors the
/// `RemoteAgentSnapshot` atomicity posture).
///
/// `url` is the FULL transcribe URL (base + `/v1/audio/transcriptions`), nil
/// when the user hasn't configured a base URL yet. `auth` is the EFFECTIVE
/// scheme (`.bearer` / `.none`), which overrides the immutable
/// `STTProvider.auth`. `certFingerprint` is the optional per-device pin (nil →
/// default ATS / system trust). Privacy: never logged or surfaced in errors.
struct CustomSTTConfig: Sendable {
    /// Full transcribe URL (base + `/v1/audio/transcriptions`); nil when the
    /// base URL is not configured. Resolved via `customSTTTranscribeURL()`.
    let url: URL?

    /// Effective model tag (default `"whisper-1"`).
    let model: String

    /// Effective auth scheme — `.bearer` (default) or `.none` (keyless local
    /// server). Overrides the immutable `STTProvider.auth`.
    let auth: STTAuthScheme

    /// Optional pinned SHA-256 leaf-cert fingerprint (lowercase hex). Nil →
    /// default ATS chain validation.
    let certFingerprint: String?
}

/// Fully-resolved configuration for the BYO custom OpenAI-compatible TTS
/// endpoint (`TTSProvider.customOpenAITTS`). The TTS sibling of `CustomSTTConfig`,
/// resolved in one actor hop inside `SettingsManager.activeTTSSnapshot()`. The
/// endpoint base URL, key, cert pin, and auth scheme are SHARED with custom STT
/// (`stt.custom.*` + `stt.apiKey.custom-openai`) — `url` is the FULL synthesis
/// URL (base + `/v1/audio/speech`), `auth` is the EFFECTIVE scheme overriding the
/// immutable `TTSProvider.auth`, and `certFingerprint` is the same per-device pin
/// custom STT uses. Only `model` is TTS-specific (`tts.custom.model`, default
/// `"tts-1"`) — `/v1/audio/speech` requires a `model` that varies per server.
/// Privacy: never logged or surfaced in errors.
struct CustomTTSConfig: Sendable {
    /// Full synthesis URL (base + `/v1/audio/speech`); nil when the shared base
    /// URL is not configured. Resolved via `customTTSSpeechURL()`.
    let url: URL?

    /// Effective model tag (default `"tts-1"`). Overrides `TTSProvider.model`.
    let model: String

    /// Effective auth scheme — `.bearer` (default) or `.none` (keyless local
    /// server). Shared with custom STT; overrides the immutable `TTSProvider.auth`.
    let auth: STTAuthScheme

    /// Optional pinned SHA-256 leaf-cert fingerprint (lowercase hex). Shared with
    /// custom STT. Nil → default ATS chain validation.
    let certFingerprint: String?
}

/// Owns Conduck's user settings: identity, STT API key (Keychain), and
/// cross-device preferences (iCloud KVS). Singleton actor — all access
/// awaited from outside.
actor SettingsManager {
    // MARK: - Singleton

    static let shared = SettingsManager()

    /// App Groups UserDefaults — shared between main app, Widget, and Watch
    /// targets so any reader sees the latest values without a round-trip.
    private let proAccess: @Sendable () -> ProAccessSnapshot

    /// App UI language stays device-local, separate from the synced speech hint.
    func getAppLanguage() -> AppLanguage {
        AppLanguage(rawValue: defaults.string(forKey: AppLanguageStore.selectionKey) ?? "") ?? .english
    }

    private let defaults: any DefaultsStore

    /// iCloud Key-Value Store for cross-device sync.
    private let iCloudStore: any UbiquitousStore

    /// Keychain. Every secret read/write/delete goes through here.
    private let secrets: any SecretStore

    /// iCloud account presence (`ubiquityIdentityToken` in production).
    private let cloudAvailability: any CloudAvailability
    private let contentSyncPreferences: ContentSyncPreferenceStore

    #if DEBUG
    /// Test-only: suspend ALL iCloud KVS participation — the read-fallback
    /// (`iCloudAvailable`) AND the inbound `handleICloudChange` mirror — so a suite
    /// driving the live `.shared` singleton is immune to cross-suite KVS residue and
    /// real-iCloud ServerChange echoes when the sim is signed into iCloud. Defaults
    /// off; non-suspending suites + production are unaffected. Mirrors the existing
    /// `…ForTesting` seams.
    private var iCloudSyncSuspendedForTesting = false
    func setICloudSyncSuspendedForTesting(_ suspended: Bool) {
        iCloudSyncSuspendedForTesting = suspended
    }

    /// Test-only: re-arm the one-time `testedLocally` seed
    /// (`ensureFileServerTestedLocallySeeded`). The in-process latch otherwise
    /// consumes the seed on first touch, making seed assertions order-dependent
    /// across a suite run. Callers must ALSO wipe
    /// `Constants.fileServerTestedLocallySeededKey` from App-Group defaults —
    /// this resets only the in-memory latch.
    ///
    /// Re-running the seed re-arms the FLAG only. It writes no identity stamp,
    /// so a suite that wants a lane the silent probes will actually arm on has
    /// to earn one the way production does: commit the tuple, then record a pass
    /// against it.
    func resetTestedLocallySeedForTesting() {
        didAttemptTestedLocallySeed = false
    }
    #endif

    /// Whether an iCloud *account* is evidenced on this device — the ubiquity
    /// identity token, which tracks iCloud Drive, not KVS. Cheap check — `nil`
    /// means signed out of iCloud, iCloud Drive off, or the entitlement is
    /// mis-provisioned; KVS and iCloud Keychain can both still be syncing.
    /// Gates KVS push-UP writes (publishing local values into the cloud),
    /// never cache READS: reading `iCloudStore` is always safe — it returns
    /// the local cache, and every hydration site skips an absent key.
    private var iCloudAvailable: Bool {
        #if DEBUG
        if iCloudSyncSuspendedForTesting { return false }
        #endif
        return cloudAvailability.isAvailable
    }

    /// In-process latch so the iCloud-Keychain migration is attempted at most
    /// once per actor instance (= once per process). Actor isolation makes this
    /// flag race-free. This is ONLY a per-process re-read avoidance — the real
    /// once-ever guard is the persistent App Groups `keychainSyncMigratedKey`
    /// flag checked inside `migrateSecretsToICloudKeychain()`, which holds across
    /// launches AND across the separate Shortcuts-intent / CarPlay processes.
    private var didAttemptKeychainMigration = false

    /// In-process latch so the single-slot → per-backend remote-agent migration
    /// (`migrateRemoteAgentToPerBackend()`) is attempted at most once per actor
    /// instance (= once per process). Mirrors `didAttemptKeychainMigration`. The
    /// real once-ever guard is the persistent `remoteAgentMultiGatewayMigratedKey`
    /// flag checked inside the migration; this latch only avoids re-reading that
    /// flag on every per-backend read.
    private var didAttemptRemoteAgentMigration = false

    /// In-process latch so the single-custom → roster migration
    /// (`migrateCustomVoiceEndpoint()`) is attempted at most once per actor
    /// instance (= once per process). Mirrors `didAttemptRemoteAgentMigration`.
    /// The real once-ever guard is the persistent `customVoiceEndpointMigratedKey`
    /// flag checked inside the migration.
    private var didAttemptCustomVoiceEndpointMigration = false

    /// In-process latch so the synced → device-local default-backend migration
    /// (`migrateDefaultBackendToDeviceLocal()`) is attempted at most once per
    /// actor instance. Mirrors `didAttemptRemoteAgentMigration`. The real
    /// once-ever guard is the persistent
    /// `remoteAgentDefaultBackendDeviceLocalMigratedKey` flag inside it.
    private var didAttemptDefaultBackendDeviceLocalMigration = false

    /// - Parameter dependencies: the three stores plus cloud availability and
    ///   the KVS change feed. Production passes `.processDefault`; a test builds
    ///   an isolated `.inMemory()` bundle so nothing it writes can reach the
    ///   real App Group, iCloud KVS, or Keychain.
    init(dependencies: SettingsDependencies = .processDefault,
         proAccess: @escaping @Sendable () -> ProAccessSnapshot = { ProAccess.current }) {
        self.proAccess = proAccess
        self.defaults = dependencies.defaults
        self.iCloudStore = dependencies.ubiquitous
        self.secrets = dependencies.secrets
        self.cloudAvailability = dependencies.cloudAvailability
        self.contentSyncPreferences = ContentSyncPreferenceStore(dependencies: dependencies)

        // Register for iCloud KVS external change notifications
        // UNCONDITIONALLY — no `ubiquityIdentityToken` gate. The token is nil
        // while signed out OF iCLOUD at process start, but a user who signs in
        // later must not need an app relaunch before sync resumes; an observer
        // on a dormant KVS costs nothing (no notifications fire while signed
        // out, and `synchronize()` is a harmless no-op there).
        //
        // The handler routes back through `self`, not `.shared`, so an injected
        // instance mirrors its OWN store rather than the singleton's.
        dependencies.changes.observe { [weak self] change in
            guard let self else { return }
            Task { await self.handleICloudChange(change) }
        }
    }

    // MARK: - Change notification

    /// Post `.settingsDidChangeRemotely` on the MAIN thread.
    ///
    /// `SettingsManager` is an `actor`, so a raw `NotificationCenter.post(...)`
    /// inside a setter fires on the actor's background executor. SwiftUI
    /// `.onReceive(NotificationCenter.publisher(for:))` consumers (`ContentView`,
    /// `MainWindowView`, the composer bars) run their action on the POSTING
    /// thread — so a background post mutates `@State` / `@Observable` off-main
    /// ("Publishing changes from background threads"), which forces a layout
    /// mid-pass (`_NSDetectedLayoutRecursion`) and, on the custom-voice screen,
    /// tears down the macOS `SecureField`'s out-of-process ViewBridge view →
    /// the window crash on the "Requires an API key" toggle. Marshalling the
    /// post to main makes EVERY consumer — queue-based observers AND `.onReceive`
    /// — deliver on main. `DispatchQueue.main.async` (not `Task`) keeps batched
    /// setters' posts (e.g. `deleteCustomVoiceEndpoint` calls several) in FIFO
    /// call order. `nonisolated` so it's callable from any actor-isolated setter.
    nonisolated func postSettingsDidChangeRemotely() {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: .settingsDidChangeRemotely, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .settingsDidChangeRemotely, object: nil)
            }
        }
    }

    // MARK: - Identity / Onboarding

    /// Whether the user has completed the onboarding flow on this device.
    /// App Groups UserDefaults (not iCloud-synced) — each device runs its
    /// own onboarding (Watch + iPhone have separate setup flows).
    func hasCompletedOnboarding() -> Bool {
        return defaults.bool(forKey: Constants.onboardingCompletedKey)
    }

    /// Mark onboarding as complete on this device. Called from the
    /// Completion step's "Get Started" tap.
    func markOnboardingComplete() {
        defaults.set(true, forKey: Constants.onboardingCompletedKey)
    }

    // MARK: - Screenshot & Ask one-time tip (macOS, device-local)

    /// Whether the one-time "new ⌘⇧2 Screenshot & Ask" tip should still show in
    /// the menu-bar popover start state (existing users discovering the feature).
    /// Device-local (App Groups, not iCloud-synced) — a per-machine "seen it"
    /// flag, mirroring `hasCompletedOnboarding`.
    func shouldShowScreenshotAskTip() -> Bool {
        return !defaults.bool(forKey: Constants.screenshotAskTipSeenKey)
    }

    /// Mark the Screenshot & Ask tip as seen so it never shows again. Called when
    /// the user dismisses it (its X) or uses the feature.
    func markScreenshotAskTipSeen() {
        defaults.set(true, forKey: Constants.screenshotAskTipSeenKey)
    }

    // MARK: - Gateway Primer one-time flag (device-local, synchronous)

    /// Whether the first-run gateway primer (the orientation step 0 in
    /// `GuidedGatewaySetupView`) has been acknowledged on this device. Device-local
    /// (App Groups, NOT iCloud-synced) — a per-machine "seen it" flag mirroring
    /// `hasCompletedOnboarding`.
    ///
    /// SYNCHRONOUS + `static` by design: it's read from `GuidedGatewaySetupView.init`
    /// (which can't await the actor) and written the instant the user leaves the
    /// primer (before navigation), so a rapid reopen can't beat an async actor
    /// write and re-show the screen. Reads the App-Group suite directly (mirrors
    /// `RootView`'s synchronous onboarding read). A missing/unavailable suite is
    /// treated as UNSEEN — never silently skip the primer.
    static func hasSeenGatewayPrimer(
        defaults: any DefaultsStore = SettingsDependencies.processDefault.defaults
    ) -> Bool {
        defaults.bool(forKey: Constants.gatewayPrimerSeenKey)
    }

    /// Mark the gateway primer acknowledged (synchronous App-Group write). Called
    /// from the primer's "Choose how to connect" / "Set up manually" taps — NEVER
    /// on Close, so a Close-without-choosing re-shows it next time.
    static func markGatewayPrimerSeen(
        defaults: any DefaultsStore = SettingsDependencies.processDefault.defaults
    ) {
        defaults.set(true, forKey: Constants.gatewayPrimerSeenKey)
    }

    // MARK: - Work board tutorial one-time flag (device-local)

    /// Atomically claim the introduction for the first explicit Chats → Work
    /// switch on this device. Consume before presenting: another window or an
    /// interrupted tour must not repeat it. The existing local flag also keeps
    /// people who saw an earlier tutorial from being introduced again.
    /// App-Group defaults only; this preference never enters iCloud sync.
    func claimWorkboardTutorial() -> Bool {
        guard !defaults.bool(forKey: Constants.workboardTutorialSeenKey) else { return false }
        defaults.set(true, forKey: Constants.workboardTutorialSeenKey)
        return true
    }

    // MARK: - Show in Dock (macOS, device-local)

    /// macOS "Show in Dock" preference. ON (default) = Dock-app mode
    /// (`NSApp.setActivationPolicy(.regular)` → Dock icon + top app menu +
    /// `NSStatusItem` duck); OFF = menu-bar-only utility (`.accessory` → no Dock
    /// icon / app menu, duck stays). Device-local (App Groups UserDefaults, NOT
    /// iCloud KVS — activation policy is a per-machine window-manager choice, not
    /// a synced preference). Mirrors the App-Group-only Bool shape of
    /// `hasCompletedOnboarding`. Defaults to `true`
    /// when unset via the `object(forKey:) as? Bool ?? true` read (the bare
    /// `bool(forKey:)` would default a never-written key to `false`).
    func getShowDockIcon() -> Bool {
        (defaults.object(forKey: Constants.showDockIconKey) as? Bool) ?? true
    }

    /// Persist the "Show in Dock" preference. App Groups only (no iCloud KVS —
    /// see `getShowDockIcon`). Posts `.settingsDidChangeRemotely` so any open
    /// `SettingsViewModel` re-renders the toggle consistently.
    func setShowDockIcon(_ show: Bool) {
        defaults.set(show, forKey: Constants.showDockIconKey)
        postSettingsDidChangeRemotely()
    }

    /// SYNCHRONOUS launch-path read of the "Show in Dock" preference. Reads the
    /// App Group `UserDefaults` suite directly (NOT the actor) so
    /// `AppDelegate.applicationWillFinishLaunching` can apply the activation
    /// policy WITHOUT an async actor hop (which would let a Dock icon flash
    /// before the policy switches to `.accessory`). Defaults to `true` when
    /// unset. Suite name is single-sourced from `Constants.appGroupID` — never
    /// hardcoded.
    static func showDockIconAtLaunch(
        defaults: any DefaultsStore = SettingsDependencies.processDefault.defaults
    ) -> Bool {
        (defaults.object(forKey: Constants.showDockIconKey) as? Bool) ?? true
    }

    // MARK: - iCloud-unavailable banner dismissal (device-local)

    /// Whether the user has dismissed the "iCloud unavailable" banner for the
    /// current outage episode. Read/written SYNCHRONOUSLY against the App-Group
    /// suite (NOT the actor) so the `@MainActor` `CloudSyncMonitor` can consult /
    /// flip it without an async hop — same static-launch-path idiom as
    /// `showDockIconAtLaunch()`. Sticky across launches while iCloud stays down;
    /// `CloudSyncMonitor` resets it to false when the account returns. See
    /// `Constants.iCloudBannerDismissedKey`.
    static func iCloudBannerDismissed(
        defaults: any DefaultsStore = SettingsDependencies.processDefault.defaults
    ) -> Bool {
        defaults.bool(forKey: Constants.iCloudBannerDismissedKey)
    }

    /// Persist the iCloud-banner dismissal flag (App-Group, device-local).
    static func setICloudBannerDismissed(
        _ dismissed: Bool,
        defaults: any DefaultsStore = SettingsDependencies.processDefault.defaults
    ) {
        defaults.set(dismissed, forKey: Constants.iCloudBannerDismissedKey)
    }

    // MARK: - Read replies aloud (per-surface, device-local)

    /// iOS/iPadOS "speak the reply when opened from its notification"
    /// preference. Default OFF. Device-local (App Groups UserDefaults, NOT
    /// iCloud KVS — read-aloud is an environment choice, each device keeps its
    /// own; mirrors `getShowDockIcon`'s posture with the inverted default:
    /// `object(forKey:) as? Bool ?? false`, never bare `bool(forKey:)`).
    func getSpeakReplyOnNotificationOpen() -> Bool {
        (defaults.object(forKey: Constants.speakReplyOnNotificationOpenKey) as? Bool) ?? false
    }

    /// Persist the iOS notification-open read-aloud preference. App Groups
    /// only (see `getSpeakReplyOnNotificationOpen`). Posts
    /// `.settingsDidChangeRemotely` so an open Settings view re-renders.
    func setSpeakReplyOnNotificationOpen(_ speak: Bool) {
        defaults.set(speak, forKey: Constants.speakReplyOnNotificationOpenKey)
        postSettingsDidChangeRemotely()
    }

    /// SYNCHRONOUS notification-tap-path read of the iOS notification-open
    /// read-aloud preference. Reads the App Group `UserDefaults` suite directly
    /// (NOT the actor) so the nonisolated
    /// `NotificationDelegate.didReceive` can compute the auto-speak verdict
    /// without an async actor hop (mirrors `showDockIconAtLaunch`). Defaults
    /// to `false` when unset.
    static func speakReplyOnNotificationOpenAtTap(
        defaults: any DefaultsStore = SettingsDependencies.processDefault.defaults
    ) -> Bool {
        (defaults.object(forKey: Constants.speakReplyOnNotificationOpenKey) as? Bool) ?? false
    }

    /// macOS "speak quick-lane replies on arrival" preference (menu-bar
    /// popover, ⌘⇧1 voice, ⌘⇧2 Screenshot & Ask). Default OFF. Device-local
    /// (App Groups UserDefaults, NOT iCloud KVS — per-machine choice: an
    /// office Mac stays silent while a home Mac speaks). The main-window lane
    /// never consults this (in-chat hard rule — the verdict rides
    /// `sendUserTurn(speaksReply:)` per send).
    func getSpeakQuickLaneReplies() -> Bool {
        (defaults.object(forKey: Constants.speakQuickLaneRepliesKey) as? Bool) ?? false
    }

    /// Persist the macOS quick-lane read-aloud preference. App Groups only
    /// (see `getSpeakQuickLaneReplies`). Posts `.settingsDidChangeRemotely`.
    func setSpeakQuickLaneReplies(_ speak: Bool) {
        defaults.set(speak, forKey: Constants.speakQuickLaneRepliesKey)
        postSettingsDidChangeRemotely()
    }

    // MARK: - Coordinator (device-local, never mirrored to KVS or Watch)

    // The earlier single-draft preference did not include routing with past
    // task openings. Keep the roles, but require a new opt-in for this scope.
    nonisolated static let coordinatorEnabledKey = "coordinator.chat.enabled"
    nonisolated static let coordinatorSpeakKey = "coordinator.chat.speakPrompts"
    #if os(iOS)
    nonisolated static let coordinatorShortRepliesKey = "coordinator.chat.speakShortReplies"
    #endif
    nonisolated static let coordinatorAutomaticKey = "coordinator.chat.automatic"
    nonisolated static let coordinatorStartsHereKey = "coordinator.chat.startsHere"
    nonisolated static let coordinatorProfilePrefix = "remoteAgent.coordinatorProfile."
    nonisolated static let coordinatorRoutingPreference = "coordinator.chat.routing"

    /// Only absence means the original OpenRouter default. An unreadable
    /// override must never redirect a private request to a hosted provider.
    private func coordinatorConfiguration() -> CoordinatorConfiguration {
        guard let stored = defaults.object(forKey: Self.coordinatorRoutingPreference) else { return .init() }
        guard let data = stored as? Data,
              let configuration = try? JSONDecoder().decode(CoordinatorConfiguration.self, from: data)
        else { return .init(provider: .custom, model: "") }
        return configuration
    }

    private func coordinatorToken(for configuration: CoordinatorConfiguration) -> String? {
        guard configuration.isValid else { return nil }
        if configuration.provider == .custom {
            guard let url = configuration.chatURL else { return nil }
            // The empty string is reserved for an explicitly keyless custom
            // configuration. A missing credential always remains nil.
            if configuration.auth == .none { return "" }
            return CoordinatorCredentialStore(secrets: secrets).token(for: url)
        }
        let hosted = RemoteAgentRef.builtin(.openrouter)
        guard getRemoteAgentAuthScheme(for: hosted) == .bearer,
              let token = getRemoteAgentToken(for: hosted)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return token
    }

    func coordinatorHasHostedKey() -> Bool {
        coordinatorToken(for: .init()) != nil
    }

    /// Buffered editor commit. Keep a saved credential only when the previous
    /// endpoint still matches and the user has left the secret field untouched.
    @discardableResult
    func saveCoordinatorConfiguration(_ configuration: CoordinatorConfiguration,
                                      customToken: String?, replacing original: CoordinatorRoster) -> Bool {
        let previous = coordinatorConfiguration()
        guard original.hasPro, proAccess().hasProAccess, configuration.isValid,
              previous == original.configuration, coordinatorToken(for: previous) == original.token,
              let data = try? JSONEncoder().encode(configuration) else { return false }
        let credentials = CoordinatorCredentialStore(secrets: secrets)
        if configuration.provider == .custom, configuration.auth == .bearer {
            guard let url = configuration.chatURL else { return false }
            if let customToken {
                guard credentials.save(customToken, for: url) else { return false }
            } else {
                guard previous.auth == .bearer, previous.chatURL == url, original.hasKey else { return false }
            }
        } else if previous.provider == .custom, !credentials.clear() {
            return false
        }
        if configuration != previous {
            defaults.removeObject(forKey: Self.coordinatorAutomaticKey)
            defaults.set(data, forKey: Self.coordinatorRoutingPreference)
        }
        coordinatorDidChange()
        return true
    }

    /// Forget is always available, including after a plan change. Disable
    /// routing before restoring the default so a private setup cannot switch
    /// to the hosted service until the user explicitly enables it again.
    @discardableResult
    func forgetCoordinatorEndpoint(replacing original: CoordinatorRoster) -> Bool {
        let current = coordinatorConfiguration()
        guard current.provider == .custom, current == original.configuration,
              coordinatorToken(for: current) == original.token,
              CoordinatorCredentialStore(secrets: secrets).clear() else { return false }
        let wasEnabled = coordinatorEnabled()
        setCoordinatorEnabled(false)
        defaults.removeObject(forKey: Self.coordinatorAutomaticKey)
        defaults.removeObject(forKey: Self.coordinatorRoutingPreference)
        if !wasEnabled { coordinatorDidChange() }
        return true
    }

    /// A named slot can be repointed at a different server or account. Bind
    /// descriptions to the configuration the user actually edited. Persist only
    /// a one-way stamp, never another copy of a URL, bearer token or pin.
    private struct StoredCoordinatorProfile: Codable, Sendable {
        let destination: Data
        let profile: CoordinatorProfile

        static func stamp(_ snapshot: RemoteAgentSnapshot) -> Data? {
            CoordinatorVoiceOption.stamp(
                ref: snapshot.ref.rawString, url: snapshot.url, token: snapshot.token,
                authScheme: snapshot.authScheme, model: snapshot.model, cert: snapshot.certFingerprintHex
            )
        }
    }

    func coordinatorEnabled() -> Bool {
        defaults.bool(forKey: Self.coordinatorEnabledKey)
    }

    /// This is a preference, never an entitlement. The current verified
    /// entitlement travels separately in every roster used for a decision.
    func setCoordinatorEnabled(_ enabled: Bool) {
        guard !enabled || proAccess().hasProAccess, coordinatorEnabled() != enabled else { return }
        defaults.set(enabled, forKey: Self.coordinatorEnabledKey)
        if !enabled {
            defaults.removeObject(forKey: Self.coordinatorAutomaticKey)
            defaults.removeObject(forKey: Self.coordinatorStartsHereKey)
            defaults.removeObject(forKey: Self.coordinatorSpeakKey)
            #if os(iOS)
            defaults.removeObject(forKey: Self.coordinatorShortRepliesKey)
            Task { @MainActor in CoordinatorVoiceSession.shared.cancel() }
            #endif
        }
        coordinatorDidChange()
    }

    /// Keep a deliberate switch to automatic delivery separate from enabling
    /// the feature itself. Every in-flight decision also checks the live mode.
    func coordinatorAutomatic() -> Bool {
        coordinatorEnabled() && defaults.bool(forKey: Self.coordinatorAutomaticKey)
            && coordinatorConfiguration().supportsAutomatic
    }

    func setCoordinatorAutomatic(_ enabled: Bool, for configuration: CoordinatorConfiguration? = nil) {
        let current = coordinatorConfiguration()
        guard !enabled || (current.supportsAutomatic && (configuration == nil || configuration == current)) else { return }
        setCoordinatorOption(enabled, key: Self.coordinatorAutomaticKey)
    }

    /// A launch preference only. The person's direct-chat default and every
    /// ordinary capture pointer keep their original destinations.
    func coordinatorStartsHere() -> Bool {
        coordinatorEnabled() && defaults.bool(forKey: Self.coordinatorStartsHereKey)
    }

    func setCoordinatorStartsHere(_ enabled: Bool) {
        setCoordinatorOption(enabled, key: Self.coordinatorStartsHereKey)
    }

    /// Separate from reading a gateway reply. Enabling this can disclose the
    /// short names the user chose to the configured cloud voice provider.
    func coordinatorSpeaksPrompts() -> Bool {
        coordinatorEnabled() && defaults.bool(forKey: Self.coordinatorSpeakKey)
    }

    func setCoordinatorSpeaksPrompts(_ enabled: Bool) {
        setCoordinatorOption(enabled, key: Self.coordinatorSpeakKey)
    }

    #if os(iOS)
    /// A cloud voice gets the actual answer. Permission to read a fixed
    /// question cannot grant this, or change the Watch's own reply settings.
    func coordinatorSpeaksShortReplies() -> Bool {
        coordinatorEnabled() && defaults.bool(forKey: Self.coordinatorShortRepliesKey)
            && proAccess().hasProAccess
    }

    func setCoordinatorSpeaksShortReplies(_ enabled: Bool) {
        setCoordinatorOption(enabled, key: Self.coordinatorShortRepliesKey)
    }
    #endif

    private func setCoordinatorOption(_ enabled: Bool, key: String) {
        guard !enabled || (coordinatorEnabled() && proAccess().hasProAccess),
              defaults.bool(forKey: key) != enabled else { return }
        defaults.set(enabled, forKey: key)
        coordinatorDidChange()
    }

    private func coordinatorDidChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .coordinatorSettingsDidChange, object: self)
        }
    }

    private func clearCoordinatorProfile(for ref: RemoteAgentRef) {
        let key = Self.coordinatorProfilePrefix + ref.storageKeySuffix
        guard defaults.object(forKey: key) != nil else { return }
        defaults.removeObject(forKey: key)
        coordinatorDidChange()
    }

    /// Check the exact snapshot too. Keychain access can change between the
    /// configured-ref projection and this read. Never erase a profile merely
    /// because its credential or synced configuration is temporarily absent.
    private func coordinatorSnapshot(for ref: RemoteAgentRef) -> RemoteAgentSnapshot? {
        guard let snapshot = remoteAgentSnapshot(for: ref) else { return nil }
        if snapshot.authScheme.requiresToken,
           snapshot.token?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { return nil }
        if case .builtin(let backend) = ref {
            let descriptor = RemoteAgentBackendRegistry.lookup(id: backend)
            if let required = descriptor.lockedAuthScheme, snapshot.authScheme != required { return nil }
            if descriptor.requiresModel,
               snapshot.model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { return nil }
        }
        return snapshot
    }

    private func coordinatorProfile(for snapshot: RemoteAgentSnapshot) -> CoordinatorProfile {
        let key = Self.coordinatorProfilePrefix + snapshot.ref.storageKeySuffix
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode(StoredCoordinatorProfile.self, from: data),
              stored.destination == StoredCoordinatorProfile.stamp(snapshot) else { return CoordinatorProfile() }
        return stored.profile.normalized(for: snapshot.ref)
    }

    func coordinatorProfile(for ref: RemoteAgentRef) -> CoordinatorProfile {
        guard let snapshot = coordinatorSnapshot(for: ref) else { return CoordinatorProfile() }
        return coordinatorProfile(for: snapshot)
    }

    func setCoordinatorProfile(_ profile: CoordinatorProfile, for ref: RemoteAgentRef) {
        guard let snapshot = coordinatorSnapshot(for: ref) else { return }
        _ = saveCoordinatorProfile(profile, for: snapshot)
    }

    /// Reject a stale editor without overwriting a different window's work.
    func setCoordinatorProfile(_ profile: CoordinatorProfile, reviewing snapshot: RemoteAgentSnapshot,
                               replacing original: CoordinatorProfile? = nil) -> Bool {
        guard let current = coordinatorSnapshot(for: snapshot.ref),
              snapshot.hasSameDispatchDestination(as: current),
              original.map({ coordinatorProfile(for: current) == $0 }) ?? true else { return false }
        return saveCoordinatorProfile(profile, for: current)
    }

    private func saveCoordinatorProfile(_ profile: CoordinatorProfile, for snapshot: RemoteAgentSnapshot) -> Bool {
        let value = profile.normalized(for: snapshot.ref)
        if let alias = value.voiceAlias, !CoordinatorVoiceSession.canUse([alias]) { return false }
        if value == CoordinatorProfile() {
            clearCoordinatorProfile(for: snapshot.ref)
            return true
        }
        guard let stamp = StoredCoordinatorProfile.stamp(snapshot),
              let data = try? JSONEncoder().encode(StoredCoordinatorProfile(destination: stamp, profile: value))
        else { return false }
        defaults.set(data, forKey: Self.coordinatorProfilePrefix + snapshot.ref.storageKeySuffix)
        coordinatorDidChange()
        return true
    }

    /// Resolve labels, usage limits, local purposes and actual destinations
    /// together in one actor turn. The router is independent of the selected
    /// chat model and never borrows a speech key.
    func coordinatorRoster() -> CoordinatorRoster {
        let refs = configuredRemoteAgentRefs()
        let customs = customGateways()
        var seen = Set<RemoteAgentRef>()
        let candidates = refs.compactMap { ref -> CoordinatorCandidate? in
            guard seen.insert(ref).inserted, let snapshot = coordinatorSnapshot(for: ref) else { return nil }
            return CoordinatorCandidate(
                snapshot: snapshot, name: RemoteAgentRefMetadata.displayName(for: ref, customs: customs),
                profile: coordinatorProfile(for: snapshot)
            )
        }
        let configuration = coordinatorConfiguration()
        return CoordinatorRoster(enabled: coordinatorEnabled(), hasPro: proAccess().hasProAccess,
                                 token: coordinatorToken(for: configuration), candidates: candidates,
                                 automatic: coordinatorAutomatic(), configuration: configuration)
    }

    // MARK: - Streaming replies (device-local)

    nonisolated static let streamRepliesKey = "streamReplies"

    /// Snapshot at dispatch. On iPhone and iPad, preserve the background
    /// delivery path until the user expressly opts into live replies.
    @MainActor var streamReplies: Bool {
        if let stored = defaults.object(forKey: Self.streamRepliesKey) as? Bool { return stored }
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    /// The switch is the only writer. Serialize its taps on the main actor
    /// so all open windows see the committed local value in the same order.
    @MainActor
    func setStreamReplies(_ enabled: Bool) {
        guard streamReplies != enabled else { return }
        defaults.set(enabled, forKey: Self.streamRepliesKey)
        NotificationCenter.default.post(name: .streamRepliesDidChange, object: self)
    }

    // Use the conversation's full gateway reference. Custom connections
    // share a status mapper with OpenClaw, but each has its own identity.
    nonisolated static let streamOverridePrefix = "remoteAgent.streamReplies."

    @MainActor func streamRepliesOverride(for ref: RemoteAgentRef) -> StreamRepliesOverride {
        let key = Self.streamOverridePrefix + ref.storageKeySuffix
        return defaults.string(forKey: key).flatMap(StreamRepliesOverride.init(rawValue:)) ?? .useDeviceDefault
    }

    @MainActor func streamReplies(for ref: RemoteAgentRef) -> Bool {
        switch streamRepliesOverride(for: ref) {
        case .useDeviceDefault: return streamReplies
        case .alwaysStream: return true
        case .alwaysComplete: return false
        }
    }

    @MainActor
    func setStreamRepliesOverride(_ value: StreamRepliesOverride, for ref: RemoteAgentRef) {
        let key = Self.streamOverridePrefix + ref.storageKeySuffix
        if value == .useDeviceDefault {
            guard defaults.object(forKey: key) != nil else { return }
            defaults.removeObject(forKey: key)
        } else {
            guard streamRepliesOverride(for: ref) != value else { return }
            defaults.set(value.rawValue, forKey: key)
        }
        NotificationCenter.default.post(name: .streamRepliesDidChange, object: self)
    }

    // A chat opt-in can never turn on a speaker. A gateway marked
    // complete-only, however, must stay usable on the paired wrist and
    // in the car even if their independent switches are enabled.
    #if os(iOS)
    private nonisolated static let carPlayEarlyKey = "carPlay.startSpeakingEarly"

    @MainActor var carPlayStartSpeakingEarly: Bool {
        get { defaults.bool(forKey: Self.carPlayEarlyKey) }
        set {
            defaults.set(newValue, forKey: Self.carPlayEarlyKey)
            NotificationCenter.default.post(name: .streamRepliesDidChange, object: self)
        }
    }

    @MainActor func carPlayStreamsSpeech(for ref: RemoteAgentRef) -> Bool {
        carPlayStartSpeakingEarly && streamRepliesOverride(for: ref) != .alwaysComplete
    }

    @MainActor var watchStreamReplies: Bool {
        get { defaults.bool(forKey: Constants.watchStreamRepliesKey) }
        set {
            defaults.set(newValue, forKey: Constants.watchStreamRepliesKey)
            NotificationCenter.default.post(name: .streamRepliesDidChange, object: self)
        }
    }

    @MainActor var watchStartSpeakingEarly: Bool {
        get { defaults.bool(forKey: Constants.watchStartSpeakingEarlyKey) }
        set {
            defaults.set(newValue, forKey: Constants.watchStartSpeakingEarlyKey)
            NotificationCenter.default.post(name: .streamRepliesDidChange, object: self)
        }
    }

    @MainActor var watchCompleteReplyRefs: [String] {
        defaults.dictionaryRepresentation().compactMap { key, value -> String? in
            guard key.hasPrefix(Self.streamOverridePrefix),
                  value as? String == StreamRepliesOverride.alwaysComplete.rawValue else { return nil }
            let raw = String(key.dropFirst(Self.streamOverridePrefix.count))
            return RemoteAgentRef(rawString: raw)?.rawString
        }.sorted()
    }
    #endif

    // MARK: - Menu-bar input mode (macOS, device-local)

    /// macOS menu-bar popover input mode: `.voice` (default) auto-records on
    /// summon; `.text` shows a focused text field instead. Device-local
    /// (App Groups UserDefaults, NOT iCloud KVS — per-machine ergonomic; the
    /// surface is macOS-only, so syncing buys nothing). Raw-string +
    /// fallback-to-default read, mirroring `getSessionContinuationPolicy`.
    func getMenuBarInputMode() -> MenuBarInputMode {
        guard let raw = defaults.string(forKey: Constants.menuBarInputModeKey),
              let value = MenuBarInputMode(rawValue: raw) else {
            return MenuBarInputMode.default
        }
        return value
    }

    /// Persist the menu-bar input mode. App Groups only (no iCloud KVS — see
    /// `getMenuBarInputMode`). Posts `.settingsDidChangeRemotely` so
    /// `MenuBarCoordinator` refreshes its observable mirror live — the next
    /// popover summon uses the new mode, no relaunch.
    func setMenuBarInputMode(_ value: MenuBarInputMode) {
        defaults.set(value.rawValue, forKey: Constants.menuBarInputModeKey)
        postSettingsDidChangeRemotely()
    }

    /// SYNCHRONOUS read of the menu-bar input mode. Reads the App Group
    /// `UserDefaults` suite directly (NOT the actor) so
    /// `MenuBarCoordinator.init` can seed its observable mirror without an
    /// async hop (an async seed would let the popover render the wrong input
    /// surface on a fast first summon). Mirrors `showDockIconAtLaunch()`.
    static func menuBarInputModeAtLaunch(
        defaults: any DefaultsStore = SettingsDependencies.processDefault.defaults
    ) -> MenuBarInputMode {
        guard let raw = defaults.string(forKey: Constants.menuBarInputModeKey),
              let value = MenuBarInputMode(rawValue: raw) else {
            return MenuBarInputMode.default
        }
        return value
    }

    // MARK: - STT API Key (Keychain, per-preset)
    //
    // Per-preset Keychain layout. Each preset's API key lives at
    // account `stt.apiKey.<presetID>` (helper:
    // `Constants.sttApiKeyKeychainAccount(for:)`). The zero-arg legacy
    // methods forward to the active preset for back-compat — UI/CarPlay/
    // Shortcuts call sites that haven't been provider-parameterized yet stay
    // green.

    /// Read the API key for a specific preset ID from Keychain.
    /// Returns nil if the slot is empty or Keychain is locked. Convenience
    /// over `apiKeyReadResult(forPresetID:)` for the many call sites that only
    /// need present-or-not; anything that must distinguish "missing" from
    /// "unreadable" (degraded-state UI, the outcome ring, snapshots) reads the
    /// typed result instead.
    func getAPIKey(forPresetID presetID: String) -> String? {
        if case .present(let key) = apiKeyReadResult(forPresetID: presetID) {
            return key
        }
        return nil
    }

    /// TYPED Keychain read for a preset's API key — distinguishes a genuinely
    /// absent key (`.missing`, `errSecItemNotFound`) from a key the Keychain
    /// could not return (`.unreadable`: locked/auth-failed/IPC error, or a
    /// success with malformed/empty payload). The old nil-collapse made a
    /// temporarily-unreadable credential indistinguishable from a missing one.
    /// Classification itself is the pure `APIKeyReadResult.classify` (testable
    /// unsigned); this method only performs the live `SecItemCopyMatching`.
    func apiKeyReadResult(forPresetID presetID: String) -> APIKeyReadResult {
        // Self-trigger the iCloud-Keychain migration before the first read in
        // this process — covers headless Shortcuts-intent / CarPlay processes
        // that never run the app's launch wiring (else the sync-only query below
        // would miss an un-migrated non-sync key and silently fail).
        ensureKeychainMigrated()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.sttApiKeyKeychainAccount(for: presetID),
            // iCloud-Keychain-synced item (Part B). A synchronizable item is a
            // DISTINCT keychain item from a non-sync one with the same account,
            // so every steady-state op must carry this flag for round-trip
            // consistency. Migration (B2) runs at launch first, so a plain
            // `true` (not `kSecAttrSynchronizableAny`) is unambiguous here.
            kSecAttrSynchronizable as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        let (status, result) = secrets.copyMatching(query)
        return APIKeyReadResult.classify(status: status, data: result as? Data)
    }

    /// Write a preset's API key to Keychain with
    /// `kSecAttrAccessibleAfterFirstUnlock` (Watch
    /// ControlWidget cold-launch path needs key available before unlock).
    /// - Throws: `AppError.settingsLoadFailed` on failure.
    func setAPIKey(_ key: String, forPresetID presetID: String) throws {
        guard let data = key.data(using: .utf8) else {
            throw AppError.settingsLoadFailed
        }

        let account = Constants.sttApiKeyKeychainAccount(for: presetID)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: account,
            // iCloud-Keychain-synced item (Part B) — synchronizable items are
            // distinct from non-sync ones, so the update query AND the add
            // (below, built from this `query`) must both carry the flag.
            kSecAttrSynchronizable as String: true
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = secrets.update(query, attributes: attributes)

        if updateStatus == errSecSuccess {
            // Post on every successful write (add OR update) so observers
            // — `PhoneSessionManager` and `CarPlaySettings`
            // — re-broadcast / refresh with the new key. First-time
            // onboarding paste fires through the add branch below.
            postSettingsDidChangeRemotely()
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            // Accessibility must be set at add time — immutable thereafter.
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

            let addStatus = secrets.add(addQuery)
            guard addStatus == errSecSuccess else {
                throw AppError.settingsLoadFailed
            }
            postSettingsDidChangeRemotely()
            return
        }

        throw AppError.settingsLoadFailed
    }

    /// Remove a preset's API key from Keychain.
    func clearAPIKey(forPresetID presetID: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.sttApiKeyKeychainAccount(for: presetID),
            // Match the synchronizable item (Part B) — a non-sync delete query
            // would miss the iCloud-synced item, leaving it (and its sync copies)
            // alive on other devices.
            kSecAttrSynchronizable as String: true
        ]

        let status = secrets.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppError.settingsLoadFailed
        }
        // Post so observers (CarPlaySettings, PhoneSessionManager's
        // observer) refresh / re-broadcast — the cleared slot may have
        // been the active preset.
        if status == errSecSuccess {
            postSettingsDidChangeRemotely()
        }
    }

    /// Return the set of preset IDs that currently have a key in Keychain.
    /// Used by the Settings picker to render dot-state per row without
    /// loading every key value into memory.
    ///
    /// Implementation: query all generic-password items under our service
    /// (`Constants.keychainServiceName`) and filter to accounts beginning
    /// with the `stt.apiKey.` prefix. Returns an empty set on Keychain
    /// errors (read-only path — never throws).
    func presetIDsWithStoredKey() -> Set<String> {
        // Migrate before enumerating — else the sync-only enumeration would
        // report empty dot-state for un-migrated non-sync keys in a fresh process.
        ensureKeychainMigrated()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            // Enumerate the synchronizable items (Part B) — these are the
            // steady-state STT-key slots after migration. A non-sync enumeration
            // would report the picker's dot-state off the pre-migration items.
            kSecAttrSynchronizable as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]

        let (status, result) = secrets.copyMatching(query)

        // errSecItemNotFound is a normal empty result — no keys stored yet.
        var presetIDs: Set<String> = []
        if status == errSecSuccess, let items = result as? [[String: Any]] {
            let prefix = Constants.sttApiKeyKeychainAccount(for: "")
            for item in items {
                guard let account = item[kSecAttrAccount as String] as? String,
                      account.hasPrefix(prefix) else { continue }
                let presetID = String(account.dropFirst(prefix.count))
                guard !presetID.isEmpty else { continue }
                presetIDs.insert(presetID)
            }
        }

        // Apple on-device has no Keychain entry — "stored" iff TCC has
        // granted Speech Recognition. The Settings UI uses
        // `presetIDsWithStoredKey()` to decide `.empty` vs `.storedInactive`
        // / `.storedActive`; for Apple, `.authorized` is the moral
        // equivalent of "key present". Watch never reaches this branch —
        // `Speech` ships no watchOS symbols.
        #if !os(watchOS)
        if SFSpeechRecognizer.authorizationStatus() == .authorized {
            presetIDs.insert("apple-on-device")
        }
        #endif

        return presetIDs
    }

    // MARK: - STT API Key (legacy zero-arg forwarders — active preset)
    //
    // Forwarders kept so existing call sites (Onboarding, Settings UI,
    // Shortcuts intents) continue to work. New code SHOULD use the
    // preset-parameterized variants above.

    /// Read the active preset's API key from Keychain.
    /// Returns nil if no key has ever been set or if Keychain is locked.
    func getAPIKey() -> String? {
        getAPIKey(forPresetID: getActivePresetID())
    }

    /// Write the active preset's API key to Keychain.
    /// - Throws: `AppError.settingsLoadFailed` on failure.
    func setAPIKey(_ key: String) throws {
        try setAPIKey(key, forPresetID: getActivePresetID())
    }

    /// Remove the active preset's API key from Keychain.
    func clearAPIKey() throws {
        try clearAPIKey(forPresetID: getActivePresetID())
    }

    // MARK: - Preferred Language (iCloud KVS, syncs across devices)

    /// Read the user's preferred STT language hint (ISO 639-1). Nil = auto-detect.
    /// Synced cross-device via iCloud KVS using `Constants.sttPreferredLanguageKVSKey`.
    /// Reads from App Groups UserDefaults (hydrated by `performInitialSync` +
    /// `handleICloudChange`) for synchronous, cheap access.
    func getPreferredLanguage() -> String? {
        let value = defaults.string(forKey: Constants.preferredLanguageKey)
        // Treat empty string as "no preference" so a stale empty write doesn't
        // pin the user to invalid empty-string language.
        return (value?.isEmpty == false) ? value : nil
    }

    /// Write the user's preferred STT language hint. Dual-writes to KVS and
    /// local App Groups UserDefaults so reads are synchronous on subsequent
    /// launches.
    func setPreferredLanguage(_ value: String?) {
        if let value = value, !value.isEmpty {
            defaults.set(value, forKey: Constants.preferredLanguageKey)
            if iCloudAvailable {
                iCloudStore.set(value, forKey: Constants.sttPreferredLanguageKVSKey)
            }
        } else {
            defaults.removeObject(forKey: Constants.preferredLanguageKey)
            if iCloudAvailable {
                iCloudStore.removeObject(forKey: Constants.sttPreferredLanguageKVSKey)
            }
        }
    }

    // MARK: - Apple model reserve ledger (App-Group, device-local)

    /// Last Apple on-device locale identifier Conduck reserved, or nil. Used by
    /// `SettingsViewModel.reserveAppleLocale` to release only what Conduck
    /// itself pinned when the user switches languages (never another OS
    /// feature's reservation). Device-local — reservations don't sync.
    func getLastReservedAppleLocale() -> String? {
        let value = defaults.string(forKey: Constants.lastReservedAppleLocaleKey)
        return (value?.isEmpty == false) ? value : nil
    }

    /// Record the Apple on-device locale Conduck just reserved (or nil to clear).
    func setLastReservedAppleLocale(_ value: String?) {
        if let value = value, !value.isEmpty {
            defaults.set(value, forKey: Constants.lastReservedAppleLocaleKey)
        } else {
            defaults.removeObject(forKey: Constants.lastReservedAppleLocaleKey)
        }
    }

    // MARK: - Active STT Preset

    /// The active-STT pointer id this build is willing to honour, or nil when it
    /// resolves to no vendor row.
    ///
    /// ONE choke point for every site that can adopt a pointer ANOTHER DEVICE
    /// wrote — `performInitialSync()`, the `handleICloudChange` mirror, and the
    /// iCloud fallback arm of `getActivePresetID()`. Each of those alone is
    /// enough to make an unresolvable id the active provider, so the rule cannot
    /// live in only one of them.
    ///
    /// The threat is concrete: a peer still running the pre-roster build writes
    /// the bare legacy `custom-openai` id, whose singleton `stt.custom.*` slots
    /// and synchronizable Keychain key this device may still hold. Honouring it
    /// would have `activeSTTSnapshot()` POST recorded audio and a bearer token to
    /// a config no Settings screen can show or edit. FAILING CLOSED on an id this
    /// build does not recognise is the correct direction for a routing decision:
    /// the caller falls back to Apple, and the user can always pick again.
    ///
    /// Judged against `customVoiceEndpointsAcrossStores()` so a roster that has
    /// not finished mirroring locally still admits its own pointer.
    ///
    /// The LOCAL App-Group value is deliberately NOT judged here: it is written
    /// only by this device's own `setActivePresetID` and by the gated mirrors
    /// above, and `migrateCustomVoiceEndpoint()` must still read a pre-roster
    /// device's own `custom-openai` pointer to repoint it onto endpoint #1.
    private func admissibleSTTPresetID(_ candidate: String?) -> String? {
        guard let candidate, !candidate.isEmpty else { return nil }
        guard VoiceVendorRegistry.vendor(
            forSTTPresetID: candidate,
            customEndpoints: customVoiceEndpointsAcrossStores()
        ) != nil else { return nil }
        return candidate
    }

    /// Returns the current active STT preset ID. Reads App Groups
    /// `defaults` first (hydrated by the dual-write setter + the KVS
    /// observer), then iCloud KVS if available (preserves existing KVS-only
    /// users with no migration), then `Constants.sttActivePresetIDDefault`
    /// ("apple-on-device"). The `defaults` fallback fixes the provider-
    /// selection flicker for users signed out of iCloud / on unprovisioned
    /// dev builds, where KVS writes silently dropped.
    ///
    /// The iCloud arm — the one a fresh device or a reinstall reads, where no
    /// local value masks it — is gated by `admissibleSTTPresetID`, so a pointer
    /// a peer wrote that this build cannot resolve reads as Apple rather than
    /// becoming the active provider.
    func getActivePresetID() -> String {
        if let local = defaults.string(forKey: Constants.sttActivePresetIDKVSKey),
           !local.isEmpty {
            return local
        }
        if iCloudAvailable,
           let stored = admissibleSTTPresetID(iCloudStore.string(forKey: Constants.sttActivePresetIDKVSKey)) {
            return stored
        }
        return Constants.sttActivePresetIDDefault
    }

    /// Set the active STT preset ID. Dual-writes to App Groups `defaults`
    /// AND iCloud KVS (cross-device sync) and posts `.settingsDidChangeRemotely`
    /// so observers (`SettingsViewModel`, `CarPlaySettings`) refresh from the
    /// new active preset. The unconditional `defaults` write (mirroring
    /// `setSessionContinuationPolicy`) is the durable store that fixes the
    /// selection flicker when iCloud is unavailable. No-op when `newID` equals the
    /// current value to avoid spurious notification fan-out + Watch
    /// re-broadcasts on idempotent UI taps.
    func setActivePresetID(_ newID: String) {
        let current = getActivePresetID()
        guard newID != current else { return }

        defaults.set(newID, forKey: Constants.sttActivePresetIDKVSKey)
        iCloudStore.set(newID, forKey: Constants.sttActivePresetIDKVSKey)
        postSettingsDidChangeRemotely()
    }

    /// Convenience: resolve the active preset ID to its `STTProvider`
    /// registry entry. Falls back to the V1 default on unknown ID (see
    /// `STTProvider.lookup(id:)`).
    func getActiveSTTProvider() -> STTProvider {
        STTProvider.lookup(id: getActivePresetID())
    }

    /// First CONFIGURED cloud/custom STT preset id (a network provider with a key
    /// stored in Keychain) — the "Use cloud voice" fallback target when Apple
    /// on-device hits a genuine hard failure (unsupported language / failed
    /// model self-heal). Excludes `apple-on-device` (no Keychain slot; itself the
    /// failing provider) and any preset that resolves to an in-process transport.
    /// nil when the user has no cloud STT key configured → the caller falls back
    /// to "Open Voice Settings". Read-only Keychain enumeration (never throws).
    ///
    /// GATED ON A RENDERABLE VENDOR ROW. The enumeration source is the KEYCHAIN,
    /// which can hold accounts the vendor catalog does not list — the legacy
    /// singleton `custom-openai` slot above all, which the roster migration
    /// COPIES rather than moves. Recovering onto one of those would POST recorded
    /// audio and a bearer token to an endpoint the user can neither see nor edit
    /// in Settings, so an id `VoiceVendorRegistry` cannot resolve is skipped. The
    /// roster is read once and passed down, so every candidate is judged against
    /// the same instant's vendor list.
    func firstConfiguredCloudSTTPresetID() -> String? {
        let endpoints = customVoiceEndpoints()
        for id in presetIDsWithStoredKey() where id != "apple-on-device" {
            guard STTProvider.lookup(id: id).transport != .inProcess,
                  VoiceVendorRegistry.vendor(forSTTPresetID: id, customEndpoints: endpoints) != nil
            else { continue }
            return id
        }
        return nil
    }

    // MARK: - Apple on-device engine mode

    /// Which on-device Apple engine the `apple-on-device` provider runs.
    /// Read App Groups `defaults` first (hydrated by the dual-write setter +
    /// KVS observer), then iCloud KVS, then the `.dictation` default. Same
    /// read-through shape as `getActivePresetID()` so a fresh / iCloud-signed-
    /// out install resolves to keyboard dictation (no download) deterministically.
    func getAppleOnDeviceEngineMode() -> AppleOnDeviceEngineMode {
        if let local = defaults.string(forKey: Constants.appleOnDeviceEngineModeKVSKey),
           !local.isEmpty {
            return AppleOnDeviceEngineMode.fromStored(local)
        }
        if iCloudAvailable,
           let stored = iCloudStore.string(forKey: Constants.appleOnDeviceEngineModeKVSKey),
           !stored.isEmpty {
            return AppleOnDeviceEngineMode.fromStored(stored)
        }
        return .default
    }

    /// Set the on-device Apple engine mode. Dual-writes to App Groups
    /// `defaults` + iCloud KVS and posts `.settingsDidChangeRemotely`. No-op on
    /// an idempotent set. Clone of `setActivePresetID()` semantics — the choice
    /// is non-secret + per-user, so it syncs across the user's own devices.
    func setAppleOnDeviceEngineMode(_ mode: AppleOnDeviceEngineMode) {
        let current = getAppleOnDeviceEngineMode()
        guard mode != current else { return }

        defaults.set(mode.rawValue, forKey: Constants.appleOnDeviceEngineModeKVSKey)
        iCloudStore.set(mode.rawValue, forKey: Constants.appleOnDeviceEngineModeKVSKey)
        postSettingsDidChangeRemotely()
    }

    /// Atomic snapshot of (active preset ID, its API key, the resolved
    /// `STTProvider`, the optional per-preset custom model override, and —
    /// only when the active preset is the BYO custom OpenAI-compatible
    /// endpoint — its fully-resolved `CustomSTTConfig`). Use this instead of
    /// separately calling `getAPIKey()` + `getActivePresetID()` +
    /// `getCustomSTTURL()` etc. — those hop the actor multiple times, allowing
    /// a preset switch / URL edit in between to produce a key/provider/URL
    /// mismatch. Every field is guaranteed to refer
    /// to the SAME preset because they are resolved inside one actor-isolated
    /// call.
    ///
    /// `customModel` is resolved for EVERY provider (the per-preset
    /// `stt.customModel.<id>` slot); `customConfig` is non-nil ONLY for the
    /// custom-endpoint preset (`provider.dynamicEndpointKey != nil`) — its url
    /// / model / auth / fingerprint are read in the same hop so the foreground
    /// transcribe path can't observe a half-edited config.
    func activeSTTSnapshot() -> (
        presetID: String,
        apiKey: String?,
        provider: STTProvider,
        customModel: String?,
        customConfig: CustomSTTConfig?
    ) {
        // Migrate before the snapshot's key read (no-op if already done this
        // process — the inner getAPIKey also calls it; the latch dedupes).
        ensureKeychainMigrated()
        ensureCustomVoiceEndpointMigrated()
        let id = getActivePresetID()
        let provider = STTProvider.lookup(id: id)
        let customModel = getCustomModel(forPresetID: id)
        // Resolve the full BYO-endpoint config in the SAME actor hop — only for
        // the dynamic-endpoint provider, so the 6 frozen providers pay nothing.
        // A per-uuid id (`custom-openai_<uuid>`) reads the per-uuid slots; the
        // bare legacy id (`custom-openai`) falls back to the singleton slots.
        let customConfig: CustomSTTConfig?
        if provider.dynamicEndpointKey != nil {
            if let uuid = STTProvider.customEndpointUUID(fromPresetID: id) {
                customConfig = customSTTConfig(for: uuid)
            } else {
                let fenced = Self.fencedVoiceEndpoint(customSTTTranscribeURL(),
                                                      pin: getCustomSTTCertFingerprint())
                customConfig = CustomSTTConfig(
                    url: fenced.url,
                    model: getCustomSTTModel(),
                    auth: getCustomSTTAuthScheme(),
                    certFingerprint: fenced.pin
                )
            }
        } else {
            customConfig = nil
        }
        return (
            presetID: id,
            apiKey: getAPIKey(forPresetID: id),
            provider: provider,
            customModel: customModel,
            customConfig: customConfig
        )
    }

    // MARK: - Active TTS Provider (cloud Text-to-Speech)
    //
    // Mirrors the active-STT-preset accessors. NO new Keychain slot: a
    // vendor's TTS key reads its EXISTING `stt.apiKey.<sttPresetID>` slot
    // (mapped on `TTSProvider.sharedKeySTTPresetID`, resolved in
    // `activeTTSSnapshot()`). The active-TTS pointer + per-provider voice
    // override are non-secret → App Groups + iCloud KVS dual-write.

    /// Returns the current active TTS provider ID. Reads App Groups `defaults`
    /// first (hydrated by the dual-write setter + the KVS observer), then
    /// iCloud KVS if available, then `Constants.ttsActiveProviderIDDefault`
    /// (`apple-tts`). EXACT clone of `getActivePresetID()` semantics.
    func getActiveTTSProviderID() -> String {
        if let local = defaults.string(forKey: Constants.ttsActiveProviderIDKVSKey),
           !local.isEmpty {
            return local
        }
        if iCloudAvailable,
           let stored = iCloudStore.string(forKey: Constants.ttsActiveProviderIDKVSKey),
           !stored.isEmpty {
            return stored
        }
        return Constants.ttsActiveProviderIDDefault
    }

    /// Set the active TTS provider ID. Dual-writes to App Groups `defaults`
    /// AND iCloud KVS and posts `.settingsDidChangeRemotely`. No-op when
    /// `newID` equals the current value (avoids spurious notification fan-out
    /// + Watch re-broadcast on idempotent taps). EXACT clone of
    /// `setActivePresetID()`.
    func setActiveTTSProviderID(_ newID: String) {
        let current = getActiveTTSProviderID()
        guard newID != current else { return }

        defaults.set(newID, forKey: Constants.ttsActiveProviderIDKVSKey)
        iCloudStore.set(newID, forKey: Constants.ttsActiveProviderIDKVSKey)
        postSettingsDidChangeRemotely()
    }

    /// Read a TTS provider's voice override. Nil = no override (the provider's
    /// pinned `defaultVoice` applies). Reads App Groups `defaults` (hydrated by
    /// the dual-write setter + the KVS observer) for synchronous, cheap access.
    /// Mirrors `getCustomModel(forPresetID:)`.
    func getTTSVoice(forProviderID providerID: String) -> String? {
        let value = defaults.string(forKey: Constants.ttsVoiceKey(for: providerID))
        // Treat empty string as "no override" so a stale empty write doesn't
        // pin the user to an invalid empty voice.
        return (value?.isEmpty == false) ? value : nil
    }

    /// Write a TTS provider's voice override. Dual-writes to App Groups
    /// `defaults` + iCloud KVS and posts `.settingsDidChangeRemotely`. Pass
    /// nil / empty to clear (falls back to the provider's `defaultVoice`).
    /// Mirrors `setCustomModel(_:forPresetID:)`.
    func setTTSVoice(_ value: String?, forProviderID providerID: String) {
        let key = Constants.ttsVoiceKey(for: providerID)
        if let value = value, !value.isEmpty {
            defaults.set(value, forKey: key)
            if iCloudAvailable {
                iCloudStore.set(value, forKey: key)
            }
        } else {
            defaults.removeObject(forKey: key)
            if iCloudAvailable {
                iCloudStore.removeObject(forKey: key)
            }
        }
        postSettingsDidChangeRemotely()
    }

    /// Read a TTS provider's per-provider MODEL override. Nil = no override (the
    /// provider's pinned `model` applies). Reads App Groups `defaults` (hydrated
    /// by the dual-write setter + the KVS observer) for synchronous, cheap
    /// access. The TTS sibling of `getCustomModel(forPresetID:)`. DISTINCT from
    /// `getCustomTTSModel()` — that is the BYO custom endpoint's REQUIRED model
    /// (`tts.custom.model`); this is the optional override for the 4 frozen cloud
    /// providers (Apple is withheld at the UI).
    func getTTSCustomModel(forProviderID providerID: String) -> String? {
        let value = defaults.string(forKey: Constants.ttsCustomModelKey(for: providerID))
        // Treat empty string as "no override" so a stale empty write doesn't pin
        // the user to an invalid empty-string model.
        return (value?.isEmpty == false) ? value : nil
    }

    /// Write a TTS provider's per-provider MODEL override. Dual-writes to App
    /// Groups `defaults` + iCloud KVS and posts `.settingsDidChangeRemotely`.
    /// Pass nil / empty to clear (falls back to the provider's pinned `model`).
    /// Mirrors `setCustomModel(_:forPresetID:)`.
    func setTTSCustomModel(_ value: String?, forProviderID providerID: String) {
        let key = Constants.ttsCustomModelKey(for: providerID)
        if let value = value, !value.isEmpty {
            defaults.set(value, forKey: key)
            if iCloudAvailable {
                iCloudStore.set(value, forKey: key)
            }
        } else {
            defaults.removeObject(forKey: key)
            if iCloudAvailable {
                iCloudStore.removeObject(forKey: key)
            }
        }
        postSettingsDidChangeRemotely()
    }

    /// Atomic snapshot of the active TTS provider's (id, its API key, the
    /// optional voice override, the optional per-provider MODEL override) in ONE
    /// actor hop. Resolves the active TTS provider id → `TTSProvider.lookup(id:)`
    /// → if the provider maps to an STT key slot (`sharedKeySTTPresetID` non-nil),
    /// read that EXISTING Keychain slot; else nil (Apple). The shared-key mapping
    /// lives on `TTSProvider` precisely so this resolution needs no STT-registry
    /// knowledge here — avoids a circular dependency and guarantees the key,
    /// voice, AND model can't tear against a concurrent active-provider switch
    /// (same one-hop rationale as `activeSTTSnapshot()`).
    ///
    /// `customModel` (the per-provider `tts.customModel.<id>` override) is
    /// resolved for EVERY provider in this hop. It is DISTINCT from the custom
    /// endpoint's `customConfig.model` (`tts.custom.model`) — the latter is the
    /// BYO endpoint's required model; the former never applies to the custom
    /// endpoint (`TTSClient` branches on `isCustomEndpoint`).
    func activeTTSSnapshot() -> TTSSnapshot {
        ttsSnapshot(forProviderID: getActiveTTSProviderID())
    }

    /// Atomic snapshot for an EXPLICIT provider id — the same one-hop
    /// resolution `activeTTSSnapshot()` composes, exposed so the Settings
    /// "Speak a sample" preview audits exactly what the STORE holds (the VM's
    /// per-row caches used to be a second, divergent read path). Key + typed
    /// key state derive from ONE `apiKeyReadResult` read (never two Keychain
    /// hits that could tear); the Apple sentinel and a keyless
    /// (`auth == .none`) custom endpoint report `.notRequired`.
    func ttsSnapshot(forProviderID id: String) -> TTSSnapshot {
        // Migrate before the key read (no-op if already done this process —
        // the inner read also calls it; the latch dedupes).
        ensureKeychainMigrated()
        ensureCustomVoiceEndpointMigrated()
        let provider = TTSProvider.lookup(id: id)
        let voice = getTTSVoice(forProviderID: id)
        let customModel = getTTSCustomModel(forProviderID: id)
        // Resolve the BYO-endpoint config in the SAME actor hop — only for the
        // dynamic-endpoint provider, so the 5 frozen providers pay nothing. The
        // URL/cert/auth are SHARED with custom STT (one server, both directions);
        // only the model is TTS-specific. Mirrors `activeSTTSnapshot()`. A per-uuid
        // id reads the per-uuid slots; the bare legacy id → the singleton slots.
        let customConfig: CustomTTSConfig?
        if provider.dynamicEndpointKey != nil {
            if let uuid = TTSProvider.customEndpointUUID(fromProviderID: id) {
                customConfig = customTTSConfig(for: uuid)
            } else {
                customConfig = customTTSConfig()
            }
        } else {
            customConfig = nil
        }

        // ONE typed Keychain read feeds BOTH the key and the key state
        // (TTSSnapshot's invariant: apiKey non-nil ⇔ keyState == .present).
        // Apple (`sharedKeySTTPresetID == nil`) and a keyless custom endpoint
        // need no key at all.
        let keyless = provider.dynamicEndpointKey != nil && customConfig?.auth == STTAuthScheme.none
        let apiKey: String?
        let keyState: APIKeyState
        if let sharedPresetID = provider.sharedKeySTTPresetID, !keyless {
            switch apiKeyReadResult(forPresetID: sharedPresetID) {
            case .present(let key):
                apiKey = key
                keyState = .present
            case .missing:
                apiKey = nil
                keyState = .missing
            case .unreadable:
                apiKey = nil
                keyState = .unreadable
            }
        } else {
            apiKey = nil
            keyState = .notRequired
        }
        return TTSSnapshot(
            providerID: id,
            apiKey: apiKey,
            keyState: keyState,
            voice: voice,
            customModel: customModel,
            customConfig: customConfig
        )
    }

    /// SECRET-FREE probe of the active TTS provider's device-local key
    /// availability — the convergence-UX read (key-readiness banner +
    /// `TTSKeyArrivalMonitor`). Derives from the same atomic
    /// `activeTTSSnapshot()` resolution so the banner can never describe a
    /// different provider than playback would use, then DROPS the key: the
    /// view model and the arrival monitor only ever hold the typed state.
    /// `keyState` means LOCAL KEY AVAILABILITY only — `.present` does not
    /// claim the provider works (wrong voice, dead endpoint, and revoked keys
    /// all still probe `.present`).
    func activeTTSKeyProbe() -> ActiveTTSKeyProbe {
        let snapshot = activeTTSSnapshot()
        let provider = TTSProvider.lookup(id: snapshot.providerID)
        return ActiveTTSKeyProbe(
            providerID: snapshot.providerID,
            keySlotID: snapshot.keyState == .notRequired ? nil : provider.sharedKeySTTPresetID,
            keyState: snapshot.keyState
        )
    }

    /// SECRET-FREE probe of whether this device's default gateway is waiting on a
    /// token — the convergence read behind `KeyArrivalMonitors.defaultGateway`.
    ///
    /// Derived from the resolver rather than from a raw slot read, so the monitor
    /// and every screen agree about what the pointer is; a second derivation could
    /// poll for a gateway the rest of the app had already given up on, or stay
    /// quiet about one it had not.
    ///
    /// NON-REPAIRING, and that is required, not tidiness: the monitor probes from
    /// a background timer and from a `.settingsDidChangeRemotely` handler, which
    /// `resolveDefaultGateway()` explicitly forbids. A poll must never adopt,
    /// bootstrap or drop a pointer — nor post the notification whose handler
    /// called it.
    func defaultGatewayTokenProbe() -> DefaultGatewayTokenProbe {
        DefaultGatewayTokenProbe(resolution: defaultGatewayVerdictWithoutRepair())
    }

    // MARK: - Cross-Device Broadcast Envelope

    /// Build the current `STTBroadcastEnvelope` payload for the active
    /// preset, stamped with a monotonic `Date().timeIntervalSinceReferenceDate`
    /// timestamp. Returns nil when the active preset has no key in Keychain
    /// (pre-onboarding or after a user-initiated clear) — `PhoneSessionManager`
    /// uses that signal to skip the `transferUserInfo` enqueue entirely
    /// (no point shipping an empty-key envelope to the Watch).
    ///
    /// Timestamp uses `timeIntervalSinceReferenceDate` (offset from 2001-01-01)
    /// rather than `timeIntervalSince1970` — both are monotonic at the
    /// resolution we need; the difference is constant and the receiver only
    /// uses `>` comparisons against its last-seen value.
    func currentBroadcastEnvelope() -> STTBroadcastEnvelope? {
        let presetID = getActivePresetID()

        // Resolve the active TTS triple in the SAME actor hop as the STT state
        // — the Watch must see a coherent STT+TTS snapshot, never a torn
        // mix of new-STT + old-TTS. `activeTTSSnapshot()` reads the TTS
        // provider's key from its SHARED `stt.apiKey.<…>` slot.
        let tts = activeTTSSnapshot()

        // Apple on-device STT — no STT Keychain key. Broadcast an envelope with
        // STT `apiKey: nil` so the Watch knows Apple is the active STT preset
        // (relay audio to iPhone instead of attempting in-process transcription
        // on Watch). Returning nil here would leave the Watch on the previous
        // (cloud) preset, sending audio + a stale key to a provider the user has
        // deselected — silent privacy regression.
        if presetID == "apple-on-device" {
            return STTBroadcastEnvelope(
                presetID: presetID,
                apiKey: nil,
                customModel: getCustomModel(forPresetID: presetID),
                ttsProviderID: tts.providerID,
                ttsApiKey: tts.apiKey,
                ttsVoice: tts.voice,
                ttsCustomModel: tts.customModel,
                timestamp: Date().timeIntervalSinceReferenceDate
            )
        }

        // A cloud TTS provider with a key must still reach the Watch even
        // when the active STT preset has no key. The old early `guard` returned
        // nil whenever the STT preset was keyless, which would silently strand
        // the Watch's TTS provider on its default. Ship the envelope when EITHER
        // the STT preset has a key OR the active TTS provider does.
        let sttKey = getAPIKey(forPresetID: presetID)
        let hasSTTKey = (sttKey?.isEmpty == false)
        let hasTTSKey = (tts.apiKey?.isEmpty == false)
        guard hasSTTKey || hasTTSKey else {
            return nil
        }
        return STTBroadcastEnvelope(
            presetID: presetID,
            apiKey: hasSTTKey ? sttKey : nil,
            customModel: getCustomModel(forPresetID: presetID),
            ttsProviderID: tts.providerID,
            ttsApiKey: tts.apiKey,
            ttsVoice: tts.voice,
            ttsCustomModel: tts.customModel,
            timestamp: Date().timeIntervalSinceReferenceDate
        )
    }

    // MARK: - STT Custom Model Override (App Groups + iCloud KVS)
    //
    // The per-preset optional model override (Feature 1). Non-secret →
    // App Groups UserDefaults + iCloud KVS dual-write (mirrors
    // `preferredLanguage`). Empty string = "no override" → the provider's
    // pinned default `model`. Stored under `Constants.sttCustomModelKey(for:)`
    // (`stt.customModel.<presetID>`) in BOTH stores so it rides iCloud across
    // the user's devices. Resolved inside `activeSTTSnapshot()` so key +
    // provider + model bind in one actor hop (preserves the torn-read fix).

    /// Read a preset's custom model override. Nil = no override (the provider's
    /// pinned default applies). Reads App Groups `defaults` (hydrated by the
    /// dual-write setter + the KVS observer) for synchronous, cheap access.
    func getCustomModel(forPresetID presetID: String) -> String? {
        let value = defaults.string(forKey: Constants.sttCustomModelKey(for: presetID))
        // Treat empty string as "no override" so a stale empty write doesn't
        // pin the user to an invalid empty-string model.
        return (value?.isEmpty == false) ? value : nil
    }

    /// Write a preset's custom model override. Dual-writes to KVS + local App
    /// Groups UserDefaults so reads are synchronous on subsequent launches, and
    /// posts `.settingsDidChangeRemotely` so observers (`SettingsViewModel`,
    /// `PhoneSessionManager` re-broadcast) react. Pass nil / empty to clear.
    func setCustomModel(_ value: String?, forPresetID presetID: String) {
        let key = Constants.sttCustomModelKey(for: presetID)
        if let value = value, !value.isEmpty {
            defaults.set(value, forKey: key)
            if iCloudAvailable {
                iCloudStore.set(value, forKey: key)
            }
        } else {
            defaults.removeObject(forKey: key)
            if iCloudAvailable {
                iCloudStore.removeObject(forKey: key)
            }
        }
        postSettingsDidChangeRemotely()
    }

    // MARK: - Custom OpenAI-compatible STT endpoint (BYO) — accessors
    //
    // Storage for the 7th provider (`STTProvider.customOpenAICompat`, id
    // `custom-openai`). Cloned from the `remoteAgent*` gateway accessors:
    //   - URL / model / auth scheme → App Groups + iCloud KVS (non-secret;
    //     rides iCloud across the user's devices, mirrors the gateway URL).
    //   - Cert fingerprint → App Groups local only (per-device pin, NO KVS —
    //     mirrors `remoteAgentCertFingerprintKey`).
    //   - API key → the EXISTING generic per-preset STT Keychain plumbing
    //     (account `stt.apiKey.custom-openai` via `getAPIKey(forPresetID:)` /
    //     `setAPIKey(_:forPresetID:)`); NO new Keychain code.
    //
    // The stored URL is the BASE url (user never types the path);
    // `customSTTTranscribeURL()` appends `/v1/audio/transcriptions`, mirroring
    // how the gateway appends `/v1/models`.

    /// Read the custom STT endpoint's BASE URL the user pasted in Settings.
    /// Nil = not configured. Reads `defaults` first, then falls back to iCloud
    /// KVS so the URL survives a reinstall / hydrates on a fresh device (parity
    /// with `getRemoteAgentURL()`).
    func getCustomSTTURL() -> URL? {
        let key = Constants.customSTTURLKey
        return Self.resolveStoredURL(
            local: defaults.string(forKey: key),
            iCloud: iCloudStore.string(forKey: key),
            iCloudAvailable: iCloudAvailable
        )
    }

    /// Persist the custom STT endpoint's BASE URL. Pass nil to clear.
    /// Dual-writes App Groups + iCloud KVS (so it rides across the user's
    /// devices) and posts `.settingsDidChangeRemotely`. Mirrors
    /// `setRemoteAgentURL(_:)`, write fence included — this URL syncs to KVS
    /// exactly like the gateway's, so it is held to the same policy.
    func setCustomSTTURL(_ url: URL?) {
        let key = Constants.customSTTURLKey
        if let url {
            guard EndpointURLPolicy.isAdmissible(url) else { return }
            defaults.set(url.absoluteString, forKey: key)
            iCloudStore.set(url.absoluteString, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Resolve the full transcribe URL for the custom STT endpoint: the stored
    /// BASE url with `/v1/audio/transcriptions` appended. Nil when no base URL
    /// is configured. `URL.appending(path:)` (iOS 16+; Conduck deploys 26.5+)
    /// preserves the user's optional trailing slash and avoids double-slashing,
    /// mirroring how `RemoteAgentClient` appends `v1/chat/completions`. Read
    /// inside `activeSTTSnapshot()` so it can't tear against a concurrent edit.
    func customSTTTranscribeURL() -> URL? {
        guard let base = getCustomSTTURL() else { return nil }
        return base.appending(path: "v1/audio/transcriptions")
    }

    /// Read the custom STT endpoint's optional pinned SHA-256 fingerprint
    /// (lowercase hex). App Groups only (per-device pin, NO KVS — mirrors
    /// `getRemoteAgentCertFingerprint()`).
    func getCustomSTTCertFingerprint() -> String? {
        let raw = defaults.string(forKey: Constants.customSTTCertFingerprintKey)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Persist the custom STT endpoint's pinned fingerprint. Pass nil / empty
    /// to remove the pin (default ATS chain validation resumes). Stored
    /// lowercase (canonical form — `RemoteAgentTrustEvaluator` lowercases
    /// defensively anyway). App Groups only. Mirrors
    /// `setRemoteAgentCertFingerprint(_:)`.
    func setCustomSTTCertFingerprint(_ fingerprint: String?) {
        if let fingerprint, !fingerprint.isEmpty {
            defaults.set(fingerprint.lowercased(), forKey: Constants.customSTTCertFingerprintKey)
        } else {
            defaults.removeObject(forKey: Constants.customSTTCertFingerprintKey)
        }
        postSettingsDidChangeRemotely()
    }

    /// Read the custom STT endpoint's model. Defaults to `"whisper-1"` (the
    /// de-facto self-hosted Whisper tag) when unset. Reads App Groups
    /// `defaults` for synchronous, cheap access (hydrated by the dual-write
    /// setter + the KVS observer).
    func getCustomSTTModel() -> String {
        let value = defaults.string(forKey: Constants.customSTTModelKey)
        return (value?.isEmpty == false) ? value! : "whisper-1"
    }

    /// Persist the custom STT endpoint's model. Dual-writes App Groups + iCloud
    /// KVS and posts `.settingsDidChangeRemotely`. Pass nil / empty to fall back
    /// to the `"whisper-1"` default.
    func setCustomSTTModel(_ value: String?) {
        let key = Constants.customSTTModelKey
        if let value = value, !value.isEmpty {
            defaults.set(value, forKey: key)
            iCloudStore.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Read the custom STT endpoint's auth scheme. `.bearer` (default) or
    /// `.none` (keyless local server). Stored as the raw string `"bearer"` /
    /// `"none"`; an unknown / unset value falls back to `.bearer`
    /// (forward-compat). Reads App Groups `defaults` for synchronous access.
    func getCustomSTTAuthScheme() -> STTAuthScheme {
        let raw = defaults.string(forKey: Constants.customSTTAuthSchemeKey)
        return raw == "none" ? .none : .bearer
    }

    /// Persist the custom STT endpoint's auth scheme. Stores the raw string
    /// (`"bearer"` / `"none"`). Dual-writes App Groups + iCloud KVS and posts
    /// `.settingsDidChangeRemotely`. Only `.bearer` / `.none` are valid for the
    /// BYO endpoint; any other scheme is coerced to `"bearer"`.
    func setCustomSTTAuthScheme(_ scheme: STTAuthScheme) {
        let key = Constants.customSTTAuthSchemeKey
        let raw = (scheme == .none) ? "none" : "bearer"
        defaults.set(raw, forKey: key)
        iCloudStore.set(raw, forKey: key)
        postSettingsDidChangeRemotely()
    }

    // MARK: - Custom OpenAI-compatible TTS endpoint (BYO) — accessors
    //
    // The custom TTS endpoint (`TTSProvider.customOpenAITTS`) SHARES the custom
    // STT endpoint's base URL (`getCustomSTTURL()`), API key
    // (`stt.apiKey.custom-openai`), cert pin (`getCustomSTTCertFingerprint()`),
    // and auth scheme (`getCustomSTTAuthScheme()`) — one server, both directions.
    // Only the synthesis PATH (`/v1/audio/speech`) and the MODEL differ from STT.

    /// Resolve the full synthesis URL for the custom TTS endpoint: the SHARED
    /// custom-STT base URL with `/v1/audio/speech` appended. Nil when no base URL
    /// is configured. Mirrors `customSTTTranscribeURL()` (which appends
    /// `/v1/audio/transcriptions` to the same base). Read inside
    /// `activeTTSSnapshot()` so it can't tear against a concurrent edit.
    func customTTSSpeechURL() -> URL? {
        guard let base = getCustomSTTURL() else { return nil }
        return base.appending(path: "v1/audio/speech")
    }

    /// Read the custom TTS endpoint's model. Defaults to `"tts-1"` (the de-facto
    /// OpenAI-compatible speech model tag) when unset. Reads App Groups `defaults`
    /// for synchronous, cheap access (hydrated by the dual-write setter + the KVS
    /// observer). Distinct from `getCustomSTTModel()` — the same server usually
    /// exposes different STT vs TTS model tags.
    func getCustomTTSModel() -> String {
        let value = defaults.string(forKey: Constants.customTTSModelKey)
        return (value?.isEmpty == false) ? value! : "tts-1"
    }

    /// Persist the custom TTS endpoint's model. Dual-writes App Groups + iCloud
    /// KVS and posts `.settingsDidChangeRemotely`. Pass nil / empty to fall back
    /// to the `"tts-1"` default. Mirrors `setCustomSTTModel(_:)`.
    func setCustomTTSModel(_ value: String?) {
        let key = Constants.customTTSModelKey
        if let value = value, !value.isEmpty {
            defaults.set(value, forKey: key)
            iCloudStore.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Resolve the full BYO custom TTS config (URL + model + shared auth + shared
    /// cert pin) in one actor hop. Used by `activeTTSSnapshot()` AND the Settings
    /// "Speak a sample" preview (which auditions a SPECIFIC provider that may not
    /// be the active one). The URL/auth/cert are shared with custom STT; only the
    /// model is TTS-specific. Mirrors how `activeSTTSnapshot()` assembles
    /// `CustomSTTConfig`.
    func customTTSConfig() -> CustomTTSConfig {
        let fenced = Self.fencedVoiceEndpoint(customTTSSpeechURL(),
                                              pin: getCustomSTTCertFingerprint())
        return CustomTTSConfig(
            url: fenced.url,
            model: getCustomTTSModel(),
            auth: getCustomSTTAuthScheme(),
            certFingerprint: fenced.pin
        )
    }

    /// The custom voice lane's READ FENCE for the pin + plain-`http` pair — the
    /// third twin of the ones in `remoteAgentSnapshot(for:)` and
    /// `fileTransferSnapshot(for:)`, and it stands for the identical reason. A
    /// saved fingerprint can never be compared on a plain-`http` address: no TLS
    /// handshake happens, so no challenge reaches `RemoteAgentTrustEvaluator` and
    /// the digest is compared against nothing. The editor refuses the combination
    /// on write and the pairing parser refuses it on import, which leaves a
    /// version-skewed peer syncing one in through KVS as the remaining route.
    ///
    /// REFUSES THE TUPLE — both halves come back nil, so the lane resolves as
    /// "not configured" rather than transcribing and speaking over an address
    /// whose pin was silently dropped. Nil-ing only the pin would be the one
    /// forbidden outcome: it leaves the user believing a protection is in force
    /// that never runs.
    ///
    /// Both directions of the lane share ONE base URL, ONE key and ONE pin, so a
    /// single fence applied at every config builder covers STT and TTS together.
    static func fencedVoiceEndpoint(_ url: URL?, pin: String?) -> (url: URL?, pin: String?) {
        guard let url, pin != nil, EndpointURLPolicy.pinCannotApply(to: url) else {
            return (url, pin)
        }
        return (nil, nil)
    }

    // MARK: - Custom voice endpoints (BYO) — per-uuid accessors (Phase B)
    //
    // `for uuid:` variants of the singleton custom-STT / custom-TTS accessors.
    // Each reads/writes the per-uuid slot (`Constants.customSTTURLKey(for:)`
    // etc.). The zero-arg legacy versions above remain for migration-read only.
    // Same dual-write / cert-per-device posture as the singletons.

    /// Read the per-uuid custom endpoint's BASE URL. Nil = not configured.
    func getCustomSTTURL(for uuid: UUID) -> URL? {
        let key = Constants.customSTTURLKey(for: uuid)
        return Self.resolveStoredURL(
            local: defaults.string(forKey: key),
            iCloud: iCloudStore.string(forKey: key),
            iCloudAvailable: iCloudAvailable
        )
    }

    /// Persist the per-uuid custom endpoint's BASE URL. Pass nil to clear.
    /// Write fence as on `setCustomSTTURL(_:)`.
    func setCustomSTTURL(_ url: URL?, for uuid: UUID) {
        let key = Constants.customSTTURLKey(for: uuid)
        if let url {
            guard EndpointURLPolicy.isAdmissible(url) else { return }
            defaults.set(url.absoluteString, forKey: key)
            iCloudStore.set(url.absoluteString, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Full STT transcribe URL for the per-uuid endpoint (base + path).
    func customSTTTranscribeURL(for uuid: UUID) -> URL? {
        guard let base = getCustomSTTURL(for: uuid) else { return nil }
        return base.appending(path: "v1/audio/transcriptions")
    }

    /// Full TTS synthesis URL for the per-uuid endpoint (shared base + path).
    func customTTSSpeechURL(for uuid: UUID) -> URL? {
        guard let base = getCustomSTTURL(for: uuid) else { return nil }
        return base.appending(path: "v1/audio/speech")
    }

    /// Read the per-uuid endpoint's pinned SHA-256 fingerprint. App Groups only.
    func getCustomSTTCertFingerprint(for uuid: UUID) -> String? {
        let raw = defaults.string(forKey: Constants.customSTTCertFingerprintKey(for: uuid))
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Persist the per-uuid endpoint's pinned fingerprint. Pass nil/empty to clear.
    func setCustomSTTCertFingerprint(_ fingerprint: String?, for uuid: UUID) {
        let key = Constants.customSTTCertFingerprintKey(for: uuid)
        if let fingerprint, !fingerprint.isEmpty {
            defaults.set(fingerprint.lowercased(), forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Read the per-uuid endpoint's STT model (default `whisper-1`).
    func getCustomSTTModel(for uuid: UUID) -> String {
        let value = defaults.string(forKey: Constants.customSTTModelKey(for: uuid))
        return (value?.isEmpty == false) ? value! : "whisper-1"
    }

    /// Persist the per-uuid endpoint's STT model. Pass nil/empty for `whisper-1`.
    func setCustomSTTModel(_ value: String?, for uuid: UUID) {
        let key = Constants.customSTTModelKey(for: uuid)
        if let value = value, !value.isEmpty {
            defaults.set(value, forKey: key)
            iCloudStore.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Read the per-uuid endpoint's TTS model (default `tts-1`).
    func getCustomTTSModel(for uuid: UUID) -> String {
        let value = defaults.string(forKey: Constants.customTTSModelKey(for: uuid))
        return (value?.isEmpty == false) ? value! : "tts-1"
    }

    /// Persist the per-uuid endpoint's TTS model. Pass nil/empty for `tts-1`.
    func setCustomTTSModel(_ value: String?, for uuid: UUID) {
        let key = Constants.customTTSModelKey(for: uuid)
        if let value = value, !value.isEmpty {
            defaults.set(value, forKey: key)
            iCloudStore.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Read the per-uuid endpoint's auth scheme (`.bearer` default / `.none`).
    func getCustomSTTAuthScheme(for uuid: UUID) -> STTAuthScheme {
        let raw = defaults.string(forKey: Constants.customSTTAuthSchemeKey(for: uuid))
        return raw == "none" ? .none : .bearer
    }

    /// Persist the per-uuid endpoint's auth scheme (`"bearer"` / `"none"`).
    func setCustomSTTAuthScheme(_ scheme: STTAuthScheme, for uuid: UUID) {
        let key = Constants.customSTTAuthSchemeKey(for: uuid)
        let raw = (scheme == .none) ? "none" : "bearer"
        defaults.set(raw, forKey: key)
        iCloudStore.set(raw, forKey: key)
        postSettingsDidChangeRemotely()
    }

    /// Resolve the full per-uuid custom STT config (URL + model + auth + cert).
    func customSTTConfig(for uuid: UUID) -> CustomSTTConfig {
        let fenced = Self.fencedVoiceEndpoint(customSTTTranscribeURL(for: uuid),
                                              pin: getCustomSTTCertFingerprint(for: uuid))
        return CustomSTTConfig(
            url: fenced.url,
            model: getCustomSTTModel(for: uuid),
            auth: getCustomSTTAuthScheme(for: uuid),
            certFingerprint: fenced.pin
        )
    }

    /// Resolve the full per-uuid custom TTS config (URL + model + shared auth +
    /// shared cert). Mirrors `customTTSConfig()` (singleton).
    func customTTSConfig(for uuid: UUID) -> CustomTTSConfig {
        let fenced = Self.fencedVoiceEndpoint(customTTSSpeechURL(for: uuid),
                                              pin: getCustomSTTCertFingerprint(for: uuid))
        return CustomTTSConfig(
            url: fenced.url,
            model: getCustomTTSModel(for: uuid),
            auth: getCustomSTTAuthScheme(for: uuid),
            certFingerprint: fenced.pin
        )
    }

    // MARK: - Custom voice endpoints — Registry (App-Group JSON + iCloud KVS)
    //
    // Clone of the custom-gateway roster CRUD. The roster JSON (id / name only)
    // is dual-written; per-uuid URL/key/cert/model/auth ride the per-uuid slots
    // above. The migration (`ensureCustomVoiceEndpointMigrated`) runs at the top
    // of `customVoiceEndpoints()` + the snapshots so any read path triggers it.

    /// The persisted custom voice-endpoint roster (id / name). App Groups first
    /// (durable), iCloud KVS fallback (fresh device / reinstall) — same read
    /// order as `persistedCustomGateways()`. Runs the one-time migration first.
    /// The KVS arm is a cache READ, deliberately not behind `iCloudAvailable`
    /// (same rule as the gateway twin): a nil ubiquity token (iCloud Drive off)
    /// does not stop KVS from syncing, and a fresh install on such a device must
    /// still see the roster.
    func customVoiceEndpoints() -> [CustomVoiceEndpoint] {
        ensureCustomVoiceEndpointMigrated()
        if let data = defaults.data(forKey: Constants.customVoiceEndpointsRegistryKey),
           let list = try? JSONDecoder().decode([CustomVoiceEndpoint].self, from: data) {
            return list
        }
        #if DEBUG
        if iCloudSyncSuspendedForTesting { return [] }
        #endif
        if let data = iCloudStore.data(forKey: Constants.customVoiceEndpointsRegistryKey),
           let list = try? JSONDecoder().decode([CustomVoiceEndpoint].self, from: data) {
            return list
        }
        return []
    }

    /// The roster as BOTH stores currently describe it — the durable list plus
    /// any endpoint that so far exists only in the iCloud copy.
    ///
    /// For `admissibleSTTPresetID`, which gates the active-STT pointer on roster
    /// membership. One KVS push can carry a peer's new endpoint AND the pointer
    /// that activates it, and the roster JSON is mirrored later in that same
    /// pass, so gating on the durable list alone would refuse a legitimate
    /// pointer for exactly the push that introduces it. Reads the iCloud copy
    /// UNGATED by `iCloudAvailable` on purpose: every caller has already
    /// established that the store is live — an inbound change notification, a
    /// sync that guards on availability, or an `iCloudAvailable` read arm.
    private func customVoiceEndpointsAcrossStores() -> [CustomVoiceEndpoint] {
        let local = customVoiceEndpoints()
        guard let data = iCloudStore.data(forKey: Constants.customVoiceEndpointsRegistryKey),
              let synced = try? JSONDecoder().decode([CustomVoiceEndpoint].self, from: data) else {
            return local
        }
        let known = Set(local.map(\.id))
        return local + synced.filter { !known.contains($0.id) }
    }

    /// One endpoint by id, or nil if absent (deleted / never created).
    func customVoiceEndpoint(id: UUID) -> CustomVoiceEndpoint? {
        customVoiceEndpoints().first { $0.id == id }
    }

    /// The endpoint count (for the cap UI gate).
    func customVoiceEndpointCount() -> Int {
        customVoiceEndpoints().count
    }

    /// Add or update an endpoint's ROSTER fields (name). Per-uuid URL/key/cert/
    /// model/auth are persisted separately via the per-uuid setters at the call
    /// site. ADD is capped at `Constants.maxCustomVoiceEndpoints` — returns
    /// `false` (UI surfaces the cap hint) when full; UPDATE never trips the cap.
    @discardableResult
    func upsertCustomVoiceEndpoint(_ endpoint: CustomVoiceEndpoint) -> Bool {
        var list = customVoiceEndpoints()
        if let index = list.firstIndex(where: { $0.id == endpoint.id }) {
            list[index] = endpoint
        } else {
            guard list.count < Constants.maxCustomVoiceEndpoints else { return false }
            list.append(endpoint)
        }
        persistCustomVoiceEndpoints(list)
        return true
    }

    /// Delete an endpoint: clears ALL its per-uuid slots (URL / key / cert /
    /// STT model / TTS model / auth) AND its roster entry. If the deleted
    /// endpoint was the active STT or TTS pointer, fall that pointer back to
    /// APPLE (stricter than the gateway fallback — a custom voice endpoint has
    /// no built-in sibling to inherit, and Apple is the universal default).
    ///
    /// Deleting the endpoint the LEGACY singleton config was migrated INTO also
    /// retires that legacy config: the bare `stt.custom.*` / `tts.custom.model`
    /// slots in BOTH stores, the per-device cert pin, and the synchronizable
    /// `stt.apiKey.custom-openai` item. `migrateCustomVoiceEndpoint()` COPIES
    /// rather than moves — a half-upgraded peer device must still find the legacy
    /// item — and this is the only collector for that copy. It has to exist: the
    /// bare `custom-openai` id has no vendor row, so no Settings screen can show
    /// or remove what it still describes, while `activeSTTSnapshot()` resolves
    /// that URL and key whenever the active pointer names the bare id. An
    /// explicit delete is also the only moment where erasing it is unambiguously
    /// what the user asked for, which is load-bearing here: the Keychain item is
    /// SYNCHRONIZABLE, so its deletion reaches every device on the account.
    func deleteCustomVoiceEndpoint(id: UUID) {
        let sttPresetID = STTProvider.customEndpointID(for: id)
        let ttsProviderID = TTSProvider.customEndpointID(for: id)
        // Decide BEFORE the roster write below. On a device that migrated on a
        // build predating the ownership stamp, the verdict seeds itself from
        // roster endpoint #1 — and the write below removes the row it reads.
        let ownsLegacyConfig = isMigratedLegacyVoiceEndpoint(id)

        // Clear the per-uuid non-secret slots.
        setCustomSTTURL(nil, for: id)
        setCustomSTTCertFingerprint(nil, for: id)
        setCustomSTTModel(nil, for: id)
        setCustomTTSModel(nil, for: id)
        defaults.removeObject(forKey: Constants.customSTTAuthSchemeKey(for: id))
        iCloudStore.removeObject(forKey: Constants.customSTTAuthSchemeKey(for: id))
        // Clear the shared Keychain key slot.
        try? clearAPIKey(forPresetID: sttPresetID)
        // Clear the per-provider TTS voice override slot (App Groups + KVS).
        defaults.removeObject(forKey: Constants.ttsVoiceKey(for: ttsProviderID))
        iCloudStore.removeObject(forKey: Constants.ttsVoiceKey(for: ttsProviderID))

        var list = customVoiceEndpoints()
        list.removeAll { $0.id == id }
        persistCustomVoiceEndpoints(list)

        // Collect this endpoint's whole per-uuid key family — anything the
        // dedicated setters above don't own. Runs AFTER the roster write, the
        // same order `deleteCustomGateway` uses, so peers see the roster shrink
        // and the slots vanish in one consistent sequence.
        purgeVoiceEndpointOwnedSlots(for: id)

        if ownsLegacyConfig {
            retireLegacyCustomVoiceConfig()
        }

        // Fall the active pointers back to Apple if they pointed at this endpoint.
        retireActiveVoicePointers(for: id)

        // Flag everything this delete removed for upload. `synchronize()` is an
        // advisory nudge, not a fence, but it runs here at the operation
        // boundary — AFTER the roster shrink, the per-uuid purge and the
        // pointer fallback — so the whole delete is dirty by the time the
        // system schedules the push. Mirrors `deleteCustomGateway`.
        iCloudStore.synchronize()
    }

    /// Fall the active STT preset and TTS provider pointers back to Apple when
    /// they name `uuid`. A custom voice endpoint has no built-in sibling to
    /// inherit, and Apple is the universal default.
    ///
    /// Shared by the EXPLICIT delete above and the inbound `.serverChange` that
    /// confirms a peer deleted the endpoint. The remote case needs it because
    /// nothing else repairs a dangling pointer: `getActivePresetID()` returns
    /// the local App-Group string verbatim and `getActiveTTSProviderID()` gates
    /// neither arm, so a pointer left naming a vanished uuid keeps resolving —
    /// `activeSTTSnapshot()` is roster-blind and would POST recorded audio and a
    /// bearer token to the endpoint the user deleted, while the Settings row
    /// silently renders whatever `STTProviderRegistry.lookup` falls back to.
    /// Voice endpoints carry no badge record (see `CustomVoiceEndpoint`), so
    /// this fallback is the only repair available on the receiving device.
    private func retireActiveVoicePointers(for uuid: UUID) {
        if getActivePresetID() == STTProvider.customEndpointID(for: uuid) {
            setActivePresetID(Constants.sttActivePresetIDDefault)   // apple-on-device
        }
        if getActiveTTSProviderID() == TTSProvider.customEndpointID(for: uuid) {
            setActiveTTSProviderID(Constants.ttsActiveProviderIDDefault)   // apple-tts
        }
    }

    /// Whether `uuid` names the endpoint `migrateCustomVoiceEndpoint()` copied
    /// the legacy singleton config into.
    ///
    /// Ownership comes from the uuid the migration STAMPED, never from a URL
    /// match: a user may legitimately add a SECOND endpoint on the same
    /// self-hosted box (different key, different model — the base URL is all a
    /// comparison could see), and a false TRUE would delete a synchronizable
    /// Keychain item off every one of the user's devices for an endpoint that
    /// never owned it. The peer that loses `stt.apiKey.custom-openai` that way is
    /// exactly the half-upgraded device the copy-not-move migration protects, and
    /// nothing on THIS device would show the damage.
    private func isMigratedLegacyVoiceEndpoint(_ uuid: UUID) -> Bool {
        migratedLegacyVoiceEndpointID() == uuid
    }

    /// The uuid of the endpoint that owns the legacy singleton config, or nil
    /// when nothing does.
    ///
    /// Answers nil while there is no legacy `stt.custom.url` left to own, and nil
    /// while no migration has claimed one — the conservative direction both ways:
    /// an unclaimed legacy copy simply stays in place, invisible and unreachable
    /// the moment the active pointer stops naming the bare id.
    ///
    /// A device that migrated on a build predating the stamp carries the flag
    /// with no uuid. Endpoint #1 is the one that migration minted (it persists
    /// the roster before anything else can append to it), so adopt it once and
    /// persist the answer. Reading the roster is also what runs a pending
    /// migration, which stamps the uuid itself — hence the roster read first.
    private func migratedLegacyVoiceEndpointID() -> UUID? {
        guard getCustomSTTURL() != nil else { return nil }
        let roster = customVoiceEndpoints()
        if let raw = defaults.string(forKey: Constants.customVoiceEndpointMigratedUUIDKey),
           let stamped = UUID(uuidString: raw) {
            return stamped
        }
        guard defaults.bool(forKey: Constants.customVoiceEndpointMigratedKey),
              let first = roster.first else { return nil }
        defaults.set(first.id.uuidString, forKey: Constants.customVoiceEndpointMigratedUUIDKey)
        return first.id
    }

    /// Erase the legacy SINGLETON custom-endpoint config — the pre-roster
    /// `stt.custom.*` / `tts.custom.model` slots from BOTH stores, the
    /// App-Group-only cert pin, and the synchronizable `stt.apiKey.custom-openai`
    /// Keychain item.
    ///
    /// Called from `deleteCustomVoiceEndpoint(id:)` ONLY, and only for the
    /// endpoint the migration copied this config into — never at migration time,
    /// where the copy is what lets a peer device still running the pre-roster
    /// build complete its own migration.
    ///
    /// The bare active pointers fall back to Apple alongside, because the ids
    /// they name (`custom-openai` / `custom-openai-tts`) resolve to no vendor row:
    /// left in place they would point the transcribe path at a config that no
    /// longer exists rather than at a provider the user can see.
    private func retireLegacyCustomVoiceConfig() {
        for key in [
            Constants.customSTTURLKey,
            Constants.customSTTModelKey,
            Constants.customSTTAuthSchemeKey,
            Constants.customTTSModelKey
        ] {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        // Per-device pin — App Groups only, never KVS (see
        // `setCustomSTTCertFingerprint(_:)`), so there is no KVS leg to remove.
        defaults.removeObject(forKey: Constants.customSTTCertFingerprintKey)
        // The ownership stamp goes with the config it named. The migration flag
        // itself STAYS — the migration really did run, and re-running it would
        // mint a duplicate endpoint from whatever it found.
        defaults.removeObject(forKey: Constants.customVoiceEndpointMigratedUUIDKey)

        try? clearAPIKey(forPresetID: STTProvider.customOpenAICompat.id)

        if getActivePresetID() == STTProvider.customOpenAICompat.id {
            setActivePresetID(Constants.sttActivePresetIDDefault)   // apple-on-device
        }
        if getActiveTTSProviderID() == TTSProvider.customOpenAITTS.id {
            setActiveTTSProviderID(Constants.ttsActiveProviderIDDefault)   // apple-tts
        }
    }

    private func persistCustomVoiceEndpoints(_ list: [CustomVoiceEndpoint]) {
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Constants.customVoiceEndpointsRegistryKey)
            iCloudStore.set(data, forKey: Constants.customVoiceEndpointsRegistryKey)
            // Flag the roster delta for upload. `synchronize()` is an advisory
            // nudge, not a fence — it promises no ordering or immediacy — but
            // without it the peers' rows wait on system scheduling alone.
            // Mirrors `persistCustomGateways`.
            iCloudStore.synchronize()
        }
        postSettingsDidChangeRemotely()
    }

    // MARK: - Custom voice endpoint migration (single-custom → roster)

    /// Self-trigger the single-custom → roster migration on the first roster /
    /// snapshot read in THIS process. The in-memory latch avoids re-reading the
    /// persistent flag on every access; the App Groups
    /// `customVoiceEndpointMigratedKey` is the real cross-process / cross-launch
    /// once-ever guard inside the migration. MUST run AFTER `ensureKeychainMigrated`
    /// (the keychain-sync migration makes the legacy `stt.apiKey.custom-openai`
    /// synchronizable so the per-uuid key copy can read it).
    private func ensureCustomVoiceEndpointMigrated() {
        guard !didAttemptCustomVoiceEndpointMigration else { return }
        didAttemptCustomVoiceEndpointMigration = true
        // SELF-ENFORCE the precondition: the migration's `copyLegacyCustomKeyToPerUUID`
        // reads the legacy `stt.apiKey.custom-openai` item, which the keychain-sync
        // migration must have promoted first — else the synchronizable read misses,
        // `errSecItemNotFound` reads as "no key", the latch sets, and the per-uuid
        // key is silently never copied (key loss). The snapshot entry points already
        // pair the two calls, but `customVoiceEndpoints()` can be the first read in
        // a process — so guarantee ordering here. The inner latch dedupes the
        // redundant call.
        ensureKeychainMigrated()
        migrateCustomVoiceEndpoint()
    }

    /// One-time, guarded migration converting the LEGACY single custom endpoint
    /// (`stt.custom.*` slots + `stt.apiKey.custom-openai` + active `custom-openai`
    /// / `custom-openai-tts` pointers) into roster endpoint #1. Clone of
    /// `migrateRemoteAgentToPerBackend` shape:
    ///   - Legacy URL empty (fresh install) → set flag, done (no endpoint).
    ///   - Legacy URL present → mint endpoint #1 ("Custom endpoint"), PERSIST the
    ///     roster + copy the non-secret slots + REPOINT the active pointers
    ///     BEFORE the keychain key-copy. Persisting first makes a retried partial
    ///     pass reuse the SAME uuid (no duplicate endpoints). Then gate the flag
    ///     on the keychain copy outcome (`copyLegacyCustomKeyToPerUUID`): set the
    ///     flag only if the copy confirms (or there was no key); else leave it
    ///     unset so the next launch retries the (idempotent) pass.
    private func migrateCustomVoiceEndpoint() {
        // Persistent once-ever guard.
        guard !defaults.bool(forKey: Constants.customVoiceEndpointMigratedKey) else {
            return
        }

        // No legacy base URL = fresh install (or single custom never configured).
        // Mark migrated; no endpoint created.
        guard let legacyURL = getCustomSTTURL() else {
            defaults.set(true, forKey: Constants.customVoiceEndpointMigratedKey)
            return
        }

        // Reuse an already-persisted endpoint #1 on a retried partial pass
        // (persist-first guarantees the uuid is stable). Else mint a fresh one.
        let existing = (try? JSONDecoder().decode(
            [CustomVoiceEndpoint].self,
            from: defaults.data(forKey: Constants.customVoiceEndpointsRegistryKey) ?? Data()
        )) ?? []
        let endpoint = existing.first ?? CustomVoiceEndpoint(
            id: UUID(),
            name: String(localized: "settings.voice.custom.defaultName", defaultValue: "Custom endpoint", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        )
        let uuid = endpoint.id

        // Persist the roster FIRST (idempotent — overwrites with the same record).
        if existing.first(where: { $0.id == uuid }) == nil {
            persistCustomVoiceEndpoints(existing + [endpoint])
        }

        // Stamp WHICH endpoint now owns the legacy singleton config, so the one
        // delete that may retire it (`deleteCustomVoiceEndpoint`) identifies its
        // owner by uuid instead of by a URL match a second endpoint on the same
        // self-hosted box would also satisfy. Idempotent on a retried pass — the
        // persisted roster keeps the uuid stable.
        defaults.set(uuid.uuidString, forKey: Constants.customVoiceEndpointMigratedUUIDKey)

        // Copy the non-secret slots into the per-uuid slots (idempotent).
        setCustomSTTURL(legacyURL, for: uuid)
        setCustomSTTModel(getCustomSTTModel(), for: uuid)
        setCustomTTSModel(getCustomTTSModel(), for: uuid)
        setCustomSTTAuthScheme(getCustomSTTAuthScheme(), for: uuid)
        if let legacyCert = getCustomSTTCertFingerprint() {
            setCustomSTTCertFingerprint(legacyCert, for: uuid)
        }

        // Repoint the active pointers (bare legacy id → per-uuid id) so the
        // active endpoint keeps working after the bare id stops resolving config.
        if getActivePresetID() == STTProvider.customOpenAICompat.id {
            setActivePresetID(STTProvider.customEndpointID(for: uuid))
        }
        if getActiveTTSProviderID() == TTSProvider.customOpenAITTS.id {
            setActiveTTSProviderID(TTSProvider.customEndpointID(for: uuid))
        }

        // Keychain key copy — the only signing-gated step. Gate the flag on it.
        let keyCopySucceeded = copyLegacyCustomKeyToPerUUID(uuid)
        if keyCopySucceeded {
            defaults.set(true, forKey: Constants.customVoiceEndpointMigratedKey)
        }
        // else: leave the flag unset — next launch retries the idempotent pass
        // (the persisted roster keeps the same uuid, so no duplicate endpoint).
    }

    /// Copy the legacy synchronizable STT key (account
    /// `stt.apiKey.custom-openai`) into the per-uuid slot
    /// (`stt.apiKey.custom-openai_<uuid>`) via `SecItemAdd`, tolerating
    /// `errSecDuplicateItem`. Does NOT delete the legacy item (a mid-migration
    /// second device must still find it). Mirrors
    /// `copyLegacyRemoteAgentTokenToPerBackend`.
    ///
    /// Returns `true` when there was no legacy key (read `errSecItemNotFound` —
    /// nothing keychain-gated), or the copy confirmed
    /// (`errSecSuccess` / `errSecDuplicateItem`); `false` on any other failure
    /// (locked keychain, missing entitlement) → caller leaves the flag unset.
    private func copyLegacyCustomKeyToPerUUID(_ uuid: UUID) -> Bool {
        let readQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.sttApiKeyKeychainAccount(for: STTProvider.customOpenAICompat.id),
            kSecAttrSynchronizable as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        let (readStatus, result) = secrets.copyMatching(readQuery)

        if readStatus == errSecItemNotFound {
            return true   // keyless / no legacy key — nothing to wait on.
        }
        guard readStatus == errSecSuccess, let data = result as? Data else {
            return false   // locked keychain / unexpected — retry next launch.
        }

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.sttApiKeyKeychainAccount(for: STTProvider.customEndpointID(for: uuid)),
            kSecAttrSynchronizable as String: true,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: data
        ]
        let addStatus = secrets.add(addQuery)
        return addStatus == errSecSuccess || addStatus == errSecDuplicateItem
    }

    /// Test-only seam: reset the in-process latch + run the migration
    /// synchronously, returning whether the persistent flag is set afterward.
    /// Mirrors `runRemoteAgentMigrationForTesting()`. NOT used by app code.
    func runCustomVoiceEndpointMigrationForTesting() -> Bool {
        ensureKeychainMigrated()
        didAttemptCustomVoiceEndpointMigration = false
        ensureCustomVoiceEndpointMigrated()
        return defaults.bool(forKey: Constants.customVoiceEndpointMigratedKey)
    }

    /// Test-only seam: reset ONLY the in-process migration latch WITHOUT running
    /// the migration (mirrors `resetRemoteAgentMigrationLatchForTesting()`).
    func resetCustomVoiceEndpointMigrationLatchForTesting() {
        didAttemptCustomVoiceEndpointMigration = false
    }

    // MARK: - Remote Agent (Personal AI) — accessors
    //
    // Settings: Personal AI. Mirrors the STT per-preset Keychain +
    // App Groups / KVS shape (lines 93–179 + 281–328 above). Storage layout:
    //   - Backend / URL / fingerprint / activeSessionID → App Groups
    //     UserDefaults (`Constants.remoteAgent*Key`). Pull-only on Watch
    //     via the envelope.
    //   - Token → Keychain account `Constants.remoteAgentTokenKeychainAccount`
    //     with `kSecAttrAccessibleAfterFirstUnlock` (Watch cold-launch
    //     parity with the STT key slot).
    //
    // No `mutate-and-not-post` mutations — every writer posts
    // `.settingsDidChangeRemotely` so `PhoneSessionManager`'s existing
    // observer enqueues a Watch re-broadcast and `SettingsViewModel`
    // refreshes from a single source.

    /// Read the user-selected backend, or nil if Settings has never been
    /// configured. Forward-compat: an unknown raw value returns nil so a
    /// future schema addition can ride alongside V1 without crashing here.
    func getRemoteAgentBackend() -> RemoteAgentBackend? {
        guard let raw = defaults.string(forKey: Constants.remoteAgentBackendKey),
              let backend = RemoteAgentBackend(rawValue: raw) else {
            return nil
        }
        return backend
    }

    /// Persist the user-selected backend. Pass nil to clear (used by
    /// `clearRemoteAgent`-style flows). Dual-writes to iCloud KVS
    /// so the Watch resolves the backend on a cold ControlWidget launch with no
    /// live envelope (cold-launch fix).
    func setRemoteAgentBackend(_ backend: RemoteAgentBackend?) {
        if let backend {
            defaults.set(backend.rawValue, forKey: Constants.remoteAgentBackendKey)
            iCloudStore.set(backend.rawValue, forKey: Constants.remoteAgentBackendKey)
        } else {
            defaults.removeObject(forKey: Constants.remoteAgentBackendKey)
            iCloudStore.removeObject(forKey: Constants.remoteAgentBackendKey)
        }
        postSettingsDidChangeRemotely()
    }

    /// Pure resolution of a stored endpoint URL: local App Groups `defaults`
    /// wins; else iCloud KVS (only when iCloud is available). Mirrors the
    /// defaults-first-then-KVS-fallback pattern of `getActivePresetID()` /
    /// `defaultRemoteAgentBackend()` — the gateway URL is the one synced
    /// setting that previously read `defaults` only, so it vanished on a
    /// reinstall (wiped App Group container) even though the setter had
    /// dual-written it to KVS. Pure + static so it is unit-testable headless
    /// (the live KVS + `iCloudAvailable` path can't run unsigned).
    ///
    /// This is the READ FENCE for every URL Conduck persists — the gateway URL
    /// (legacy + per-ref), the file-server URL, and the custom voice-endpoint
    /// URL all resolve through it. A stored string is admitted only if it still
    /// satisfies `EndpointURLPolicy` (https + real host + no `user:password@`),
    /// so a value written before that policy existed — or synced in through KVS
    /// by a version-skewed peer device running an older build — can never be
    /// requested, whatever the write-side guards on THIS build do.
    ///
    /// An inadmissible value is SKIPPED, not terminal: a contaminated local
    /// value must still fall through to a clean KVS one (and vice versa), or a
    /// single bad slot on one device would mask a perfectly good synced config.
    static func resolveStoredURL(local: String?, iCloud: String?, iCloudAvailable: Bool) -> URL? {
        if let url = EndpointURLPolicy.admissibleURL(from: local) {
            return url
        }
        if iCloudAvailable, let url = EndpointURLPolicy.admissibleURL(from: iCloud) {
            return url
        }
        return nil
    }

    /// Read the gateway base URL the user pasted in Settings. Nil = not
    /// configured. Reads `defaults` first, then falls back to iCloud KVS so the
    /// URL survives a reinstall / hydrates on a fresh device (parity with the
    /// preset / default-backend getters).
    func getRemoteAgentURL() -> URL? {
        let key = Constants.remoteAgentURLKey
        return Self.resolveStoredURL(
            local: defaults.string(forKey: key),
            iCloud: iCloudStore.string(forKey: key),
            iCloudAvailable: iCloudAvailable
        )
    }

    /// Persist the gateway base URL. Pass nil to clear. Dual-writes to iCloud
    /// KVS so the Watch resolves the URL on a cold ControlWidget launch
    /// with no live envelope (cold-launch fix).
    ///
    /// WRITE FENCE (all persisted-URL setters carry it): an inadmissible URL is
    /// REFUSED outright — neither store is touched and no change is posted. The
    /// UI guards upstream give the user an actionable reason; this one exists so
    /// a migration, a background path, or a future caller cannot reintroduce the
    /// privacy bug silently. Refusing rather than clearing keeps a good stored
    /// value intact when a bad write is attempted over it. See
    /// `EndpointURLPolicy`.
    ///
    /// Returns `false` iff the fence refused the write, so a caller that
    /// reports "saved" can tell the difference between a persisted URL and a
    /// rejected one. Clearing (nil) always succeeds. `@discardableResult`
    /// because migrations and teardown paths legitimately ignore it.
    @discardableResult
    func setRemoteAgentURL(_ url: URL?) -> Bool {
        if let url {
            guard EndpointURLPolicy.isAdmissible(url) else { return false }
            defaults.set(url.absoluteString, forKey: Constants.remoteAgentURLKey)
            iCloudStore.set(url.absoluteString, forKey: Constants.remoteAgentURLKey)
        } else {
            defaults.removeObject(forKey: Constants.remoteAgentURLKey)
            iCloudStore.removeObject(forKey: Constants.remoteAgentURLKey)
        }
        postSettingsDidChangeRemotely()
        return true
    }

    /// Read the gateway bearer token from Keychain. Returns nil if the
    /// slot is empty or Keychain is locked. Privacy: NEVER log the value.
    func getRemoteAgentToken() -> String? {
        // Migrate before the first token read in this process — covers the
        // headless converse path (Shortcuts intent / CarPlay) that reads the
        // bearer token without running the app's launch wiring.
        ensureKeychainMigrated()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.remoteAgentTokenKeychainAccount,
            // iCloud-Keychain-synced item (Part B) — every steady-state token op
            // carries this flag so it round-trips against the same synchronizable
            // item the setter / migration created.
            kSecAttrSynchronizable as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        let (status, result) = secrets.copyMatching(query)

        guard status == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else {
            return nil
        }
        return token
    }

    /// Write the gateway bearer token to Keychain with
    /// `kSecAttrAccessibleAfterFirstUnlock` (Watch ControlWidget cold-
    /// launch parity with the STT key slot).
    /// - Throws: `AppError.settingsLoadFailed` on Keychain failure.
    func setRemoteAgentToken(_ token: String) throws {
        guard let data = token.data(using: .utf8) else {
            throw AppError.settingsLoadFailed
        }

        let account = Constants.remoteAgentTokenKeychainAccount
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: account,
            // iCloud-Keychain-synced item (Part B) — the update query AND the add
            // (below, built from this `query`) must both carry the flag so the
            // token syncs across the user's iPhone/iPad/Mac.
            kSecAttrSynchronizable as String: true
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = secrets.update(query, attributes: attributes)

        if updateStatus == errSecSuccess {
            postSettingsDidChangeRemotely()
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            // Accessibility immutable after add — set at add time.
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

            let addStatus = secrets.add(addQuery)
            guard addStatus == errSecSuccess else {
                throw AppError.settingsLoadFailed
            }
            postSettingsDidChangeRemotely()
            return
        }

        throw AppError.settingsLoadFailed
    }

    /// Remove the gateway bearer token from Keychain. No-op if already
    /// absent; throws only on a real Keychain failure.
    func clearRemoteAgentToken() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.remoteAgentTokenKeychainAccount,
            // Match the synchronizable item (Part B) — a non-sync delete would
            // miss the iCloud-synced token, leaving it alive on other devices.
            kSecAttrSynchronizable as String: true
        ]

        let status = secrets.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppError.settingsLoadFailed
        }
        if status == errSecSuccess {
            postSettingsDidChangeRemotely()
        }
    }

    /// Read the optional pinned SHA-256 fingerprint (lowercase hex).
    func getRemoteAgentCertFingerprint() -> String? {
        let raw = defaults.string(forKey: Constants.remoteAgentCertFingerprintKey)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Persist the pinned fingerprint. Pass nil / empty to remove the pin
    /// (default ATS chain validation resumes).
    func setRemoteAgentCertFingerprint(_ fingerprint: String?) {
        if let fingerprint, !fingerprint.isEmpty {
            // Normalise to lowercase — `RemoteAgentTrustEvaluator` does
            // a defensive `.lowercased()` compare anyway, but storing
            // canonical-form means tests / debugging see a single shape.
            defaults.set(fingerprint.lowercased(), forKey: Constants.remoteAgentCertFingerprintKey)
        } else {
            defaults.removeObject(forKey: Constants.remoteAgentCertFingerprintKey)
        }
        postSettingsDidChangeRemotely()
    }

    // MARK: - Remote Agent (Personal AI) — Per-Backend (multi-gateway) accessors
    //
    // Multi-gateway: each backend (OpenClaw / Hermes) owns its own URL / token /
    // cert slot keyed by raw value, so both can be configured at once. Exact
    // parameterized clones of the single-slot block above + the STT per-preset
    // shape (`getAPIKey(forPresetID:)` etc.). The single-slot accessors above
    // are RETAINED — the migration reads them; later work rewires call sites.
    //
    // The active-conversation/session pointer stays GLOBAL — it is
    // NOT cloned per backend; `remoteAgentSnapshot(for:)` reads the global
    // session slot.

    /// Read a SPECIFIC backend's gateway URL. Nil = not configured for that
    /// backend. Reads `defaults` first, then falls back to iCloud KVS (parity
    /// with the preset / default-backend getters) so the URL survives a
    /// reinstall / hydrates on a fresh device — the setter dual-writes to KVS,
    /// and `configuredRemoteAgentBackends()` gates on this URL, so a missing
    /// fallback made the gateway read "not configured" after uninstall.
    func getRemoteAgentURL(for ref: RemoteAgentRef) -> URL? {
        // Fixed-endpoint built-ins (hosted-model backends like OpenRouter) are
        // AUTHORITATIVE on the descriptor's app-fixed URL — a stored value (from
        // pairing / KVS / a stale write) must NEVER override it. Self-hosted
        // built-ins (OpenClaw / Hermes, `fixedURL == nil`) and customs fall
        // through to the stored-slot resolution below unchanged.
        if case .builtin(let backend) = ref,
           let fixedURL = RemoteAgentBackendRegistry.lookup(id: backend).fixedURL {
            return fixedURL
        }
        let key = Constants.remoteAgentURLKey(for: ref)
        return Self.resolveStoredURL(
            local: defaults.string(forKey: key),
            iCloud: iCloudStore.string(forKey: key),
            iCloudAvailable: iCloudAvailable
        )
    }

    /// Built-in convenience overload — forwards to the ref-based canonical.
    func getRemoteAgentURL(for backend: RemoteAgentBackend) -> URL? {
        getRemoteAgentURL(for: .builtin(backend))
    }

    /// Persist a SPECIFIC backend's gateway URL. Pass nil to clear. Dual-writes
    /// App Groups + iCloud KVS (cold-launch parity) and posts
    /// `.settingsDidChangeRemotely`. Carries the write fence documented on
    /// `setRemoteAgentURL(_:)` — this is the setter that actually puts a gateway
    /// URL into KVS, so it is the last line before a credential-bearing string
    /// would leave the Keychain boundary.
    ///
    /// Returns `false` iff the fence refused the write — see
    /// `setRemoteAgentURL(_:)` for why the caller needs to know.
    @discardableResult
    func setRemoteAgentURL(_ url: URL?, for ref: RemoteAgentRef) -> Bool {
        let key = Constants.remoteAgentURLKey(for: ref)
        if let url {
            guard EndpointURLPolicy.isAdmissible(url) else { return false }
            if let previous = getRemoteAgentURL(for: ref), previous != url {
                clearCoordinatorProfile(for: ref)
            }
            defaults.set(url.absoluteString, forKey: key)
            iCloudStore.set(url.absoluteString, forKey: key)
        } else {
            clearCoordinatorProfile(for: ref)
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
        return true
    }

    /// Built-in convenience overload — forwards to the ref-based canonical.
    @discardableResult
    func setRemoteAgentURL(_ url: URL?, for backend: RemoteAgentBackend) -> Bool {
        setRemoteAgentURL(url, for: .builtin(backend))
    }

    /// Read a SPECIFIC ref's `model` slot. Nil = none stored. Reads `defaults`
    /// first, then falls back to iCloud KVS (parity with the URL getter so a
    /// hosted-model backend's model survives a reinstall / hydrates on a fresh
    /// device). Only hosted-model built-ins (OpenRouter) write here; OpenClaw /
    /// Hermes never do, and customs keep their model on the roster entry. An
    /// empty stored value resolves to nil (treated as "none").
    func getRemoteAgentModel(for ref: RemoteAgentRef) -> String? {
        let key = Constants.remoteAgentModelKey(for: ref)
        let stored = defaults.string(forKey: key)
            ?? (iCloudAvailable ? iCloudStore.string(forKey: key) : nil)
        guard let stored, !stored.isEmpty else { return nil }
        return stored
    }

    /// Persist a SPECIFIC ref's `model`. Pass nil — or an empty string — to
    /// clear. Dual-writes App Groups + iCloud KVS (cold-launch parity,
    /// mirroring `setRemoteAgentURL`) and posts `.settingsDidChangeRemotely`.
    func setRemoteAgentModel(_ model: String?, for ref: RemoteAgentRef) {
        let key = Constants.remoteAgentModelKey(for: ref)
        if let model, !model.isEmpty {
            defaults.set(model, forKey: key)
            iCloudStore.set(model, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Read a SPECIFIC ref's auth scheme. Reads `defaults` first, then iCloud
    /// KVS (parity with the URL getter so a gateway's keyless posture survives a
    /// reinstall / hydrates on a fresh device). A missing / undecodable value
    /// resolves to `.bearer` (fail closed) — keyless is NEVER inferred from
    /// absence (a Keychain token read can fail transiently; an explicit
    /// persisted `.none` is the only keyless signal).
    func getRemoteAgentAuthScheme(for ref: RemoteAgentRef) -> RemoteAgentAuthScheme {
        let key = Constants.remoteAgentAuthSchemeKey(for: ref)
        let raw = defaults.string(forKey: key) ?? (iCloudAvailable ? iCloudStore.string(forKey: key) : nil)
        return RemoteAgentAuthScheme.from(rawValue: raw)
    }

    /// Built-in convenience overload — forwards to the ref-based canonical.
    func getRemoteAgentAuthScheme(for backend: RemoteAgentBackend) -> RemoteAgentAuthScheme {
        getRemoteAgentAuthScheme(for: .builtin(backend))
    }

    /// Whether ANY raw per-ref config slot is stored (local or KVS) — the
    /// "was this ref ever saved?" probe for save-rollback classification.
    /// Reads the RAW slots deliberately: `getRemoteAgentURL` synthesizes a URL
    /// for fixed-endpoint built-ins and `getRemoteAgentAuthScheme` defaults a
    /// missing value, so neither getter can distinguish "saved before" from
    /// "never touched".
    func hasStoredRemoteAgentSlots(for ref: RemoteAgentRef) -> Bool {
        let urlKey = Constants.remoteAgentURLKey(for: ref)
        let schemeKey = Constants.remoteAgentAuthSchemeKey(for: ref)
        if defaults.string(forKey: urlKey) != nil { return true }
        if defaults.string(forKey: schemeKey) != nil { return true }
        guard iCloudAvailable else { return false }
        return iCloudStore.string(forKey: urlKey) != nil
            || iCloudStore.string(forKey: schemeKey) != nil
    }

    /// Persist a SPECIFIC ref's auth scheme. Dual-writes App Groups + iCloud KVS
    /// (cold-launch parity, mirroring `setRemoteAgentURL`) and posts
    /// `.settingsDidChangeRemotely`. `.bearer` is the default, but it is written
    /// explicitly (not omitted) so a later read never has to distinguish
    /// "defaulted" from "chose bearer".
    func setRemoteAgentAuthScheme(_ scheme: RemoteAgentAuthScheme, for ref: RemoteAgentRef) {
        let key = Constants.remoteAgentAuthSchemeKey(for: ref)
        defaults.set(scheme.rawValue, forKey: key)
        iCloudStore.set(scheme.rawValue, forKey: key)
        postSettingsDidChangeRemotely()
    }

    /// Remove a ref's stored auth scheme so a subsequent read resolves to the
    /// fail-closed `.bearer` default. Called on Forget / delete so a reconfigured
    /// built-in (the ref is reused) never inherits a stale `.none`.
    ///
    /// Also removes the ref's pairing transport HINT
    /// (`remoteAgentTransportHintKey(for:)`, App-Group only): this method is the
    /// shared terminal wipe of BOTH Forget paths (the built-in
    /// `SettingsViewModel.clearRemoteAgent` branch and `deleteCustomGateway`),
    /// and the same staleness argument applies verbatim — a reconfigured
    /// gateway on the reused ref must not inherit a stale "tailscale"/"funnel"
    /// guidance hint from the forgotten config.
    func clearRemoteAgentAuthScheme(for ref: RemoteAgentRef) {
        let key = Constants.remoteAgentAuthSchemeKey(for: ref)
        defaults.removeObject(forKey: key)
        iCloudStore.removeObject(forKey: key)
        // Transport hint is App-Group only (never KVS) — single-store removal.
        defaults.removeObject(forKey: Constants.remoteAgentTransportHintKey(for: ref))
        // Same staleness argument, one step stronger: a reused ref pointed at a
        // DIFFERENT server must never inherit a "chat worked here" record the
        // forgotten gateway earned. The signature guard would already reject it,
        // but leaving it behind means a reconfigured gateway that happens to
        // reproduce the old signature would resurrect a foreign success.
        defaults.removeObject(forKey: Constants.remoteAgentLastChatSuccessKey(for: ref))
        postSettingsDidChangeRemotely()
    }

    /// Read a SPECIFIC backend's bearer token from Keychain. Nil if empty or
    /// Keychain locked. Privacy: NEVER log the value. Runs both migrations
    /// first (keychain-sync THEN multi-gateway) so a headless process that
    /// never ran launch wiring still sees a migrated per-backend token.
    func getRemoteAgentToken(for ref: RemoteAgentRef) -> String? {
        ensureKeychainMigrated()
        ensureRemoteAgentMigrated()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.remoteAgentTokenKeychainAccount(for: ref),
            kSecAttrSynchronizable as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        let (status, result) = secrets.copyMatching(query)

        guard status == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else {
            return nil
        }
        return token
    }

    /// Built-in convenience overload — forwards to the ref-based canonical.
    func getRemoteAgentToken(for backend: RemoteAgentBackend) -> String? {
        getRemoteAgentToken(for: .builtin(backend))
    }

    /// Write a SPECIFIC backend's bearer token to Keychain with
    /// `kSecAttrAccessibleAfterFirstUnlock` + `kSecAttrSynchronizable`.
    /// - Throws: `AppError.settingsLoadFailed` on Keychain failure.
    func setRemoteAgentToken(_ token: String, for ref: RemoteAgentRef) throws {
        guard let data = token.data(using: .utf8) else {
            throw AppError.settingsLoadFailed
        }

        let account = Constants.remoteAgentTokenKeychainAccount(for: ref)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: true
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = secrets.update(query, attributes: attributes)

        if updateStatus == errSecSuccess {
            postSettingsDidChangeRemotely()
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

            let addStatus = secrets.add(addQuery)
            guard addStatus == errSecSuccess else {
                throw AppError.settingsLoadFailed
            }
            postSettingsDidChangeRemotely()
            return
        }

        throw AppError.settingsLoadFailed
    }

    /// Built-in convenience overload — forwards to the ref-based canonical.
    func setRemoteAgentToken(_ token: String, for backend: RemoteAgentBackend) throws {
        try setRemoteAgentToken(token, for: .builtin(backend))
    }

    /// Remove a SPECIFIC gateway's bearer token from Keychain. No-op if absent;
    /// throws only on a real Keychain failure.
    func clearRemoteAgentToken(for ref: RemoteAgentRef) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.remoteAgentTokenKeychainAccount(for: ref),
            kSecAttrSynchronizable as String: true
        ]

        let status = secrets.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppError.settingsLoadFailed
        }
        if status == errSecSuccess {
            postSettingsDidChangeRemotely()
        }
    }

    /// Built-in convenience overload — forwards to the ref-based canonical.
    func clearRemoteAgentToken(for backend: RemoteAgentBackend) throws {
        try clearRemoteAgentToken(for: .builtin(backend))
    }

    /// Read a SPECIFIC backend's pinned SHA-256 fingerprint (lowercase hex).
    /// App Groups only (per-device pin — NO KVS, mirrors the single-slot cert
    /// posture).
    func getRemoteAgentCertFingerprint(for ref: RemoteAgentRef) -> String? {
        let raw = defaults.string(forKey: Constants.remoteAgentCertFingerprintKey(for: ref))
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Built-in convenience overload — forwards to the ref-based canonical.
    func getRemoteAgentCertFingerprint(for backend: RemoteAgentBackend) -> String? {
        getRemoteAgentCertFingerprint(for: .builtin(backend))
    }

    /// Persist a SPECIFIC backend's pinned fingerprint. Pass nil / empty to
    /// remove the pin (default ATS chain validation resumes). App Groups only.
    func setRemoteAgentCertFingerprint(_ fingerprint: String?, for ref: RemoteAgentRef) {
        let key = Constants.remoteAgentCertFingerprintKey(for: ref)
        if let fingerprint, !fingerprint.isEmpty {
            defaults.set(fingerprint.lowercased(), forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Built-in convenience overload — forwards to the ref-based canonical.
    func setRemoteAgentCertFingerprint(_ fingerprint: String?, for backend: RemoteAgentBackend) {
        setRemoteAgentCertFingerprint(fingerprint, for: .builtin(backend))
    }

    /// Read a SPECIFIC ref's transport HINT (raw `PairingPayload.Transport`
    /// value, e.g. `"tailscale"`), imported from a pairing payload. Nil = no
    /// hint imported. App Groups ONLY (per-device guidance hint — NEVER iCloud
    /// KVS, NEVER the broadcast envelope; mirrors
    /// `getRemoteAgentCertFingerprint(for:)`'s single-store posture).
    func getRemoteAgentTransportHint(for ref: RemoteAgentRef) -> String? {
        let raw = defaults.string(forKey: Constants.remoteAgentTransportHintKey(for: ref))
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Read the last recorded successful chat round-trip for a ref, **only if it
    /// still describes the CURRENT configuration**. A caller can therefore never
    /// accidentally trust a success the present config never earned: the
    /// signature comparison is inside the accessor, not left to each reader.
    ///
    /// Nil means "nothing proven from this device under this config" — which is a
    /// legitimate, neutral state (a fresh pairing, a just-edited gateway), never a
    /// failure. Renderers must say so neutrally.
    func getGatewayChatSuccess(for ref: RemoteAgentRef) -> GatewayChatSuccess? {
        guard let data = defaults.data(forKey: Constants.remoteAgentLastChatSuccessKey(for: ref)),
              let record = try? JSONDecoder().decode(GatewayChatSuccess.self, from: data),
              let expected = gatewayChatSuccessSignature(for: ref),
              record.signature == expected
        else { return nil }
        return record
    }

    /// Record a successful chat round-trip. `dispatchSignature` is the signature
    /// captured when the request was SENT — never recomputed here.
    ///
    /// `Why:` a turn can take minutes, and the user can edit the gateway while it
    /// is in flight. Recomputing at landing time would credit the NEW
    /// configuration with a success the OLD one earned, which is precisely the
    /// false claim this whole record exists to avoid. A dispatch signature that no
    /// longer matches the live config is DROPPED rather than stored.
    func recordGatewayChatSuccess(for ref: RemoteAgentRef, dispatchSignature: String, at date: Date = Date()) {
        guard let live = gatewayChatSuccessSignature(for: ref), live == dispatchSignature else { return }
        let record = GatewayChatSuccess(signature: dispatchSignature, at: date)
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: Constants.remoteAgentLastChatSuccessKey(for: ref))
    }

    /// The signature of the configuration a request is ACTUALLY being dispatched
    /// under — built from the values the caller already captured and is about to
    /// send with, never re-read from storage.
    ///
    /// `Why:` a dispatch site captures its gateway snapshot, then does real work
    /// before the request leaves (assemble history, encode the body, write it to
    /// disk, mint a pinned session). Re-reading settings at the END of that
    /// stretch means an edit landing inside it produces a signature describing
    /// the NEW configuration while the request on the wire carries the OLD one —
    /// so the old gateway's success would be stored as proof the new one works.
    /// That is the exact false claim this record exists to prevent, arriving
    /// through the back door.
    ///
    /// The pin is still read live: unlike URL / scheme / model, it is resolved by
    /// the transport at challenge time (the background delegate re-resolves it
    /// per task after a relaunch), so the live value IS the one that will be
    /// enforced — and it is what the reader compares against.
    func gatewayChatSuccessSignature(
        for ref: RemoteAgentRef,
        url: URL,
        authScheme: RemoteAgentAuthScheme,
        model: String?
    ) -> String {
        GatewayChatSuccess.signature(
            url: url,
            authScheme: authScheme,
            model: model,
            pinnedFingerprintHex: getRemoteAgentCertFingerprint(for: ref),
            kind: ref.rawString
        )
    }

    /// The signature of a ref's CURRENT stored configuration, or nil when the ref
    /// isn't configured here. Shared by the reader, the writer and every dispatch
    /// site, so all three agree on what counts as "the same configuration".
    ///
    /// Resolved THROUGH `remoteAgentSnapshot` so the model component is exactly
    /// the one that goes on the wire. Reading `getRemoteAgentModel(for:)` here
    /// instead is wrong in two directions: a CUSTOM gateway keeps its model on
    /// the roster entry and never writes that per-ref slot, so every custom
    /// signed a nil model and an edit from a working model to a broken one left
    /// the signature unchanged — the record survived a change that breaks every
    /// send. And a self-hosted built-in picks its model server-side, so a stale
    /// value in the slot would sign a model no request ever carries.
    func gatewayChatSuccessSignature(for ref: RemoteAgentRef) -> String? {
        guard let snapshot = remoteAgentSnapshot(for: ref) else { return nil }
        return gatewayChatSuccessSignature(
            for: ref,
            url: snapshot.url,
            authScheme: snapshot.authScheme,
            model: snapshot.model
        )
    }

    /// Persist a SPECIFIC ref's transport hint. Pass nil / empty to remove.
    /// App Groups ONLY (NO KVS dual-write — per `docs/ai-context/spec.md` the
    /// hint is per-device: another device may reach the same gateway over a
    /// different transport). Posts `.settingsDidChangeRemotely` like its
    /// per-ref siblings.
    func setRemoteAgentTransportHint(_ hint: String?, for ref: RemoteAgentRef) {
        let key = Constants.remoteAgentTransportHintKey(for: ref)
        if let hint, !hint.isEmpty {
            defaults.set(hint, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    // MARK: - Agent File Transfer (user-run file-server) — per-ref accessors
    //
    // File transfer. Mirrors the per-ref `remoteAgent*` storage layout so a
    // file-server is bound independently to each gateway ref (built-in OR
    // custom). Storage shapes (each cloned from its remote-agent twin):
    //   - URL → App Groups UserDefaults + iCloud KVS (rides iCloud + survives
    //     reinstall; mirrors `getRemoteAgentURL(for:)`).
    //   - Credential (basic-auth password) → Keychain, SAME service +
    //     `kSecAttrAccessibleAfterFirstUnlock` + `kSecAttrSynchronizable: true`
    //     shape as `setRemoteAgentToken(_:for:)` (account =
    //     `Constants.fileServerCredentialKeychainAccount(for:)`).
    //   - Cert fingerprint → App Groups UserDefaults ONLY (per-device pin, NO
    //     KVS — mirrors `getRemoteAgentCertFingerprint(for:)`).
    //   - Available flag → App Groups + iCloud KVS (non-secret).
    //
    // Privacy (load-bearing — see docs/ai-context/spec.md): the credential is NEVER logged,
    // printed, or surfaced in error messages. Its consumers are the file-server
    // wire request (basic-auth header), the setup guide's masked credential row
    // the user deliberately copies, and the LOCAL one-way lane-ID derivation
    // below. Every writer posts `.settingsDidChangeRemotely` so observers
    // refresh from a single source.

    /// Atomic snapshot of a ref's file-server configuration. Single actor hop —
    /// mirrors `remoteAgentSnapshot(for:)` so the upload / download / probe
    /// paths observe a consistent url / credential / pin, never a half-edited
    /// combination during a Settings-side change. `username` is always
    /// `Constants.fileServerUsername` (carried for convenience so call sites
    /// don't re-reference Constants). Privacy: never log any field.
    struct FileTransferSnapshot: Sendable, Equatable {
        /// File-server base URL (https). The PUT/GET/PROBE/DELETE path is
        /// `baseURL.appending(path: storedKey)`.
        let baseURL: URL
        /// Fixed basic-auth username — `== Constants.fileServerUsername`.
        let username: String
        /// Client-minted basic-auth password. NEVER log or surface in errors.
        let credential: String
        /// Optional per-device pinned SHA-256 leaf-cert fingerprint (lowercase
        /// hex). Nil → default ATS / system trust.
        let certFingerprintHex: String?
        /// Whether the staged Test Connection has fully passed for this ref.
        let available: Bool
        /// Whether this gateway's file-server accepts NESTED (folder) PUTs
        /// (probed at Test Connection; default true). True → uploads mint
        /// per-conversation `<convID>/<8hex>__<name>` keys; false → flat
        /// `<8hex>__<name>` keys (a gateway that rejects nested PUTs).
        ///
        /// A fact about the SERVER, which is why it also rides the pairing payload
        /// (`PairingPayload.FileServer.folderCapable`): the answer does not depend
        /// on which device asked, so a device set up by import starts from the
        /// exporting device's measured verdict instead of the optimistic default.
        /// `available` does NOT travel that way — see the pairing files for why a
        /// readiness verdict is device-local while a capability is not.
        let folderCapable: Bool
        /// Whether this gateway's file-server can LIST a collection — i.e.
        /// whether it answers `PROPFIND` (probed at the staged Test Connection's
        /// listing stage; default true). It is the whole return direction: every
        /// file an agent produces reaches the device through a `PROPFIND` of the
        /// per-dispatch output box, so a lane with this false moves bytes UP
        /// perfectly and can never bring one back.
        ///
        /// A NARROWING ON PROOF, exactly like `folderCapable`: only a structural
        /// `405`/`501` may clear it, and an ABSENT stored value therefore reads
        /// true. A fact about the SERVER rather than about this device, so it
        /// syncs like `folderCapable` does.
        ///
        /// IT IS THE DISPATCH GATE, read by `BackgroundFileTransfer.mintOutboxKey`
        /// before it spends anything and by the Watch before its own mint — one
        /// stored fact, so every surface on one gateway agrees. The alternative,
        /// letting the per-dispatch absence witness re-discover the answer on the
        /// lane itself, is not available: that witness asks about a collection
        /// that by construction does not exist, where a `405`/`501` describes the
        /// route rather than the method, so it may not conclude incapability at
        /// all. Without the gate the large plain-`nginx` population paid a
        /// `PROPFIND` on the critical path of every turn and drew an actionable
        /// fault row on every turn, forever, after every relaunch.
        ///
        /// A GATE THAT ONLY NARROWS NEEDS A WIDENER, and it has one:
        /// `FileTransferCapabilityRefresher` re-probes a narrowed lane once per
        /// launch, silently, and writes `true` back on proof — so a user who
        /// enables `PROPFIND` on their server gets file return at the next launch
        /// without doing anything, and immediately if they use the "Test again"
        /// button the amber "Uploads only" status sits directly above. Both
        /// routes go through this field, which is also what the surfaces that can
        /// measure nothing read: the Settings badge on relaunch, and the wrist,
        /// which holds no file-server credential.
        let returnCapable: Bool
        /// Whether this gateway may put files on the device automatically
        /// (default true). A PERMISSION, not a capability: `available`,
        /// `folderCapable` and `returnCapable` describe what the server can do,
        /// this describes what the user allows it to do.
        ///
        /// RESERVED — NOTHING READS IT. No dispatch, delivery or UI path
        /// branches on this value on any surface, and none is meant to yet;
        /// there is no user control that sets it either. Do not add a
        /// `if snapshot.autoDeliver` without the policy layer that gives it a
        /// meaning, and do not delete it as dead weight.
        ///
        /// It is stored, synced, carried both ways through the pairing payload
        /// (`PairingPayload.FileServer.autoDeliver` — the exporter states it, the
        /// importer commits it), couriered to the Watch
        /// (`RemoteAgentBroadcastEnvelope.fileTransferAutoDeliver`) and placed on
        /// this snapshot now — with no reader — because those five surfaces are
        /// the expensive half: each is a persisted key, a synced key or a locked
        /// wire shape, so adding the property late means a migration, a payload
        /// revision and an envelope revision, while adding the eventual `if` is
        /// one line. Riding the snapshot is part of that: a later reader gets the
        /// permission from the SAME atomic read as `available` / `folderCapable`,
        /// so it can never pair a permission from one moment with a readiness
        /// from another, and it costs no second actor hop.
        let autoDeliver: Bool
        /// How a delivered file's name is treated
        /// (`Constants.fileServerFilenamePolicyPreserve` is the only value
        /// today). RESERVED on exactly the terms `autoDeliver` above is —
        /// stored, synced, on the payload and on the envelope, read by nothing —
        /// so the retrofit that gives it meaning changes behaviour without
        /// touching storage, sync, the payload or the Watch envelope again. An
        /// unrecognised stored value resolves to the default.
        let filenamePolicy: String

        /// Explicit memberwise init so the two delivery-policy fields can carry
        /// their defaults — a synthesized memberwise init can't default a `let`.
        /// The defaults are the SAME ones `getFileServerAutoDeliver` /
        /// `getFileServerFilenamePolicy` return for an unset ref, so a synthetic
        /// snapshot (the staged Test Connection's draft tuple, test fixtures)
        /// describes the same permission a real one would.
        init(
            baseURL: URL,
            username: String,
            credential: String,
            certFingerprintHex: String?,
            available: Bool,
            folderCapable: Bool,
            // Defaulted true for the same reason its stored form defaults true:
            // it is a narrowing applied on proof, so a synthetic snapshot (the
            // staged test's draft tuple, a fixture) that has measured nothing
            // must describe a capable lane rather than stamp one incapable.
            returnCapable: Bool = true,
            autoDeliver: Bool = true,
            filenamePolicy: String = Constants.fileServerFilenamePolicyPreserve
        ) {
            self.baseURL = baseURL
            self.username = username
            self.credential = credential
            self.certFingerprintHex = certFingerprintHex
            self.available = available
            self.folderCapable = folderCapable
            self.returnCapable = returnCapable
            self.autoDeliver = autoDeliver
            self.filenamePolicy = filenamePolicy
        }

        /// Opaque per-process fingerprint of the lane's IDENTITY — url +
        /// credential + pin, the fields a config edit changes; excludes the
        /// mutable verdict fields (`available`, `folderCapable`). The ONE
        /// definition of "what counts as an identity change", shared by
        /// DiagnosticsRunner's stale-result guard and the capability
        /// refresher's apply-guard — two independent definitions could
        /// disagree and let a stale probe verdict apply to a repointed lane.
        /// `returnCapable` is excluded on the same terms as the other two
        /// verdicts: it is measured ABOUT this identity, so folding it in would
        /// make a lane change identity the moment a test told us something.
        /// Hashed so no secret sits in a comparable field; both operands of
        /// any comparison are produced in the same process run, so the
        /// per-process Hasher seed cancels out. Never logged.
        var identitySignature: String {
            var hasher = Hasher()
            hasher.combine(baseURL.absoluteString)
            hasher.combine(credential)
            hasher.combine(certFingerprintHex)
            return "\(hasher.finalize())"
        }

        /// Stable, one-way identity for the durable file lane (URL +
        /// credential). Stored with a pending macOS output scan so crash
        /// recovery can prove that the CURRENT lane is the one used for that
        /// dispatch. The pin and mutable readiness/capability verdicts are
        /// deliberately excluded: a pin is device-local, while the durable
        /// server namespace is defined by URL + credential.
        ///
        /// Domain separation + UInt64 big-endian length prefixes make the byte
        /// encoding unambiguous. Only the SHA-256 digest is persisted or synced;
        /// the credential itself remains Keychain-only and is never logged.
        var durableLaneID: String {
            var input = Data("conduck.file-lane.v1\0".utf8)
            Self.appendLengthPrefixed(Data(baseURL.absoluteString.utf8), to: &input)
            Self.appendLengthPrefixed(Data(credential.utf8), to: &input)
            return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        }

        /// Stable, one-way stamp of EVERYTHING a device-local proof was measured
        /// against — the durable lane (URL + credential) AND this device's
        /// optional certificate pin. Persisted beside a `testedLocally` flag so
        /// the flag records which SERVER this device tested, not merely which
        /// gateway slot; a stored stamp that no longer equals the current lane's
        /// is a lane that moved under the proof, and the proof is void.
        ///
        /// THE PERSISTABLE SIBLING OF `identitySignature`, which covers the same
        /// three fields but cannot be stored: `Hasher` is seeded randomly per
        /// process, so its output is comparable only against another value
        /// produced in the same run — write it to disk and every relaunch reads
        /// back a mismatch. `identitySignature` stays the right tool for an
        /// in-flight apply-guard (both operands are minted moments apart in one
        /// process, and it is cheaper); this one is the right tool for anything
        /// that has to survive a launch.
        ///
        /// `durableLaneID` alone is not enough either: it deliberately excludes
        /// the pin, because the durable server namespace is defined by URL +
        /// credential and a pin is device-local. A pin is exactly what a probe's
        /// transport rides on, though, so a device whose pin changed has not
        /// proven the connection it is about to make — hence both, folded
        /// together here rather than stored as two keys.
        ///
        /// Domain-separated and length-prefixed on the same terms as
        /// `durableLaneID`. Only the SHA-256 digest is persisted: the credential
        /// stays Keychain-only, the fingerprint stays in its own App-Group key,
        /// and neither is ever recoverable from — or logged through — this value.
        var localProofStamp: String {
            var input = Data("conduck.file-lane.local-proof.v1\0".utf8)
            Self.appendLengthPrefixed(Data(durableLaneID.utf8), to: &input)
            // Absent and empty are the same state: `setFileServerCertFingerprint`
            // removes the key for an empty string, so no lane can ever store one
            // and the two can never need telling apart.
            Self.appendLengthPrefixed(Data((certFingerprintHex ?? "").utf8), to: &input)
            return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        }

        private static func appendLengthPrefixed(_ value: Data, to data: inout Data) {
            var length = UInt64(value.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(value)
        }
    }

    /// Read a ref's file-server base URL. Nil = not configured. Reads
    /// `defaults` first, then falls back to iCloud KVS (parity with
    /// `getRemoteAgentURL(for:)`) so the URL survives a reinstall / hydrates on
    /// a fresh device.
    func getFileServerURL(for ref: RemoteAgentRef) -> URL? {
        let key = Constants.fileServerURLKey(for: ref)
        return Self.resolveStoredURL(
            local: defaults.string(forKey: key),
            iCloud: iCloudStore.string(forKey: key),
            iCloudAvailable: iCloudAvailable
        )
    }

    /// Persist a ref's file-server base URL. Pass nil to clear. Dual-writes
    /// App Groups + iCloud KVS (mirrors `setRemoteAgentURL(_:for:)`) and posts
    /// `.settingsDidChangeRemotely`. Same write fence as the gateway setters.
    func setFileServerURL(_ url: URL?, for ref: RemoteAgentRef) {
        let key = Constants.fileServerURLKey(for: ref)
        if let url {
            guard EndpointURLPolicy.isAdmissible(url) else { return }
            defaults.set(url.absoluteString, forKey: key)
            iCloudStore.set(url.absoluteString, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Read a ref's client-minted file-server credential from Keychain. Nil if
    /// the slot is empty or Keychain is locked. Privacy: NEVER log the value.
    /// Same synchronizable-read shape as `getRemoteAgentToken(for:)`.
    func getFileServerCredential(for ref: RemoteAgentRef) -> String? {
        // Migrate before the first secret read in this process — covers
        // headless processes (Shortcuts intent / CarPlay) that never ran the
        // app's launch wiring, mirroring `getRemoteAgentToken(for:)`.
        ensureKeychainMigrated()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.fileServerCredentialKeychainAccount(for: ref),
            // iCloud-Keychain-synced item — every steady-state op carries this
            // flag so it round-trips against the same synchronizable item the
            // setter created (parity with the gateway-token slot).
            kSecAttrSynchronizable as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        let (status, result) = secrets.copyMatching(query)

        guard status == errSecSuccess,
              let data = result as? Data,
              let credential = String(data: data, encoding: .utf8) else {
            return nil
        }
        return credential
    }

    /// Write a ref's client-minted file-server credential to Keychain with
    /// `kSecAttrAccessibleAfterFirstUnlock` + `kSecAttrSynchronizable` — the
    /// EXACT shape of `setRemoteAgentToken(_:for:)`.
    /// - Throws: `AppError.settingsLoadFailed` on Keychain failure.
    func setFileServerCredential(_ password: String, for ref: RemoteAgentRef) throws {
        guard let data = password.data(using: .utf8) else {
            throw AppError.settingsLoadFailed
        }

        let account = Constants.fileServerCredentialKeychainAccount(for: ref)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: account,
            // Synchronizable items are distinct from non-sync ones, so both the
            // update query AND the add (below) must carry the flag.
            kSecAttrSynchronizable as String: true
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = secrets.update(query, attributes: attributes)

        if updateStatus == errSecSuccess {
            postSettingsDidChangeRemotely()
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            // Accessibility immutable after add — set at add time.
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

            let addStatus = secrets.add(addQuery)
            guard addStatus == errSecSuccess else {
                throw AppError.settingsLoadFailed
            }
            postSettingsDidChangeRemotely()
            return
        }

        throw AppError.settingsLoadFailed
    }

    /// Remove a ref's file-server credential from Keychain. No-op if already
    /// absent; throws only on a real Keychain failure. Mirrors
    /// `clearRemoteAgentToken(for:)`.
    func clearFileServerCredential(for ref: RemoteAgentRef) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.fileServerCredentialKeychainAccount(for: ref),
            // Match the synchronizable item — a non-sync delete would miss the
            // iCloud-synced credential, leaving it alive on other devices.
            kSecAttrSynchronizable as String: true
        ]

        let status = secrets.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppError.settingsLoadFailed
        }
        if status == errSecSuccess {
            postSettingsDidChangeRemotely()
        }
    }

    /// Read a ref's pinned file-server SHA-256 fingerprint (lowercase hex).
    /// App Groups only (per-device pin — NO KVS, mirrors
    /// `getRemoteAgentCertFingerprint(for:)`).
    func getFileServerCertFingerprint(for ref: RemoteAgentRef) -> String? {
        let raw = defaults.string(forKey: Constants.fileServerCertFingerprintKey(for: ref))
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Persist a ref's pinned file-server fingerprint. Pass nil / empty to
    /// remove the pin (default ATS chain validation resumes). Stored lowercase
    /// (canonical form). App Groups only. Mirrors
    /// `setRemoteAgentCertFingerprint(_:for:)`.
    func setFileServerCertFingerprint(_ fingerprint: String?, for ref: RemoteAgentRef) {
        let key = Constants.fileServerCertFingerprintKey(for: ref)
        if let fingerprint, !fingerprint.isEmpty {
            defaults.set(fingerprint.lowercased(), forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        postSettingsDidChangeRemotely()
    }

    /// Read a ref's "file transfer is ready" flag. Default false when unset
    /// (the `object(forKey:) as? Bool ?? false` read documents intent and lets
    /// a future default flip in one place). Set true ONLY after the staged Test
    /// Connection fully passes.
    func getFileTransferAvailable(for ref: RemoteAgentRef) -> Bool {
        (defaults.object(forKey: Constants.fileTransferAvailableKey(for: ref)) as? Bool) ?? false
    }

    /// Persist a ref's "file transfer is ready" flag. Dual-writes App Groups +
    /// iCloud KVS so the composer on another device knows the file affordance
    /// is enabled, and posts `.settingsDidChangeRemotely`.
    func setFileTransferAvailable(_ available: Bool, for ref: RemoteAgentRef) {
        let key = Constants.fileTransferAvailableKey(for: ref)
        defaults.set(available, forKey: key)
        iCloudStore.set(available, forKey: key)
        postSettingsDidChangeRemotely()
    }

    /// Read a ref's "file-server accepts nested (folder) PUTs" flag. Default
    /// TRUE when unset — an un-probed / legacy ref (and every rclone deployment)
    /// gets the per-conversation folder layout; only a Test-Connection
    /// nested-probe FAILURE flips it false. (`object(forKey:) as? Bool ?? true`
    /// documents the default-true intent.)
    func getFileServerFolderCapable(for ref: RemoteAgentRef) -> Bool {
        (defaults.object(forKey: Constants.fileServerFolderCapableKey(for: ref)) as? Bool) ?? true
    }

    /// Persist a ref's folder-capability flag. Dual-writes App Groups + iCloud
    /// KVS (a second device's composer must mint matching keys) and posts
    /// `.settingsDidChangeRemotely`.
    func setFileServerFolderCapable(_ capable: Bool, for ref: RemoteAgentRef) {
        let key = Constants.fileServerFolderCapableKey(for: ref)
        defaults.set(capable, forKey: key)
        iCloudStore.set(capable, forKey: key)
        postSettingsDidChangeRemotely()
    }

    /// Read a ref's "may this gateway put files on my device automatically"
    /// permission. Default TRUE when unset, so every existing ref keeps today's
    /// behaviour and only an explicit user `false` is ever stored.
    /// (`object(forKey:) as? Bool ?? true` documents the default-true intent.)
    func getFileServerAutoDeliver(for ref: RemoteAgentRef) -> Bool {
        (defaults.object(forKey: Constants.fileServerAutoDeliverKey(for: ref)) as? Bool) ?? true
    }

    /// Read a ref's delivered-filename policy. Returns
    /// `Constants.fileServerFilenamePolicyPreserve` when unset OR when the
    /// stored value is one this build does not recognise — resolving forward to
    /// the known default is what keeps a newer device's write from stranding an
    /// older one's file lane.
    func getFileServerFilenamePolicy(for ref: RemoteAgentRef) -> String {
        let stored = defaults.string(forKey: Constants.fileServerFilenamePolicyKey(for: ref))
        guard let stored, Self.fileServerFilenamePolicies.contains(stored) else {
            return Constants.fileServerFilenamePolicyPreserve
        }
        return stored
    }

    /// Every filename policy this build understands. One entry today; the set
    /// exists so `getFileServerFilenamePolicy` can reject an unknown value
    /// rather than hand a meaningless string to the delivery path.
    private static let fileServerFilenamePolicies: Set<String> = [
        Constants.fileServerFilenamePolicyPreserve
    ]

    /// Read a ref's "THIS device ran a passing staged Test Connection on this
    /// SLOT" flag. Default false. App Groups ONLY (device-local provenance —
    /// `available` stops proving local testing once the inbound KVS mirror
    /// ships). Runs the one-time seed first so a pre-mirror `available=true`
    /// (which could only have come from a local test) is honoured on the first
    /// read after update.
    ///
    /// THE WEAKER OF THE TWO READS, and the difference decides whether an
    /// automated request may leave this device. This one answers a question
    /// about the SLOT and says nothing about which server currently occupies
    /// it, so a peer that repointed the slot leaves it standing. Anything that
    /// arms a silent probe — anything that would write to, or open a connection
    /// at, the server — must use `isFileServerLocallyProven(_:for:)` instead,
    /// which additionally requires the stored identity stamp to match the lane
    /// in hand.
    ///
    /// The remaining callers of this one want exactly the slot-scoped answer:
    /// the pairing EXPORT asks "did a staged test on this device ever measure
    /// this gateway's folder behaviour" before it puts a `folderCapable` verdict
    /// on the wire, and a FAILED credential rotation restores the flag it
    /// captured moments earlier over an unchanged tuple.
    func getFileServerTestedLocally(for ref: RemoteAgentRef) -> Bool {
        ensureFileServerTestedLocallySeeded()
        return defaults.bool(forKey: Constants.fileServerTestedLocallyKey(for: ref))
    }

    /// Whether this device holds proof it staged-tested the file server that
    /// `snapshot` describes — the flag AND a stored identity stamp equal to that
    /// lane's `localProofStamp`. THE ARMING READ: every silent, automated probe
    /// gates on this, because the flag alone records a tested SLOT while a probe
    /// opens a connection to whatever server is in the slot right now.
    ///
    /// Any of three things revokes the proof, all three folded into the one
    /// comparison: a repointed URL, a rotated credential, a changed (or newly
    /// added, or removed) certificate pin. Each of them means the connection
    /// this device is about to make is not the connection it once proved.
    ///
    /// A MISSING STAMP IS NOT PROOF. A flag stored without one — by the one-time
    /// migration seed, or by a build that predates the stamp — arms nothing, and
    /// it is deliberately not back-filled on read: back-filling would stamp
    /// whichever server occupies the slot at that moment, which is precisely the
    /// unproven server the rule exists to keep probes away from. The cost is one
    /// Test Connection to re-arm the upgrade-only probes, which is the
    /// conservative outcome the arming rule is built to produce.
    ///
    /// Takes the snapshot rather than re-deriving it: every caller already holds
    /// the ready snapshot it is about to probe, and re-reading here would open a
    /// window where the stamp is checked against a lane other than the one the
    /// request will use.
    func isFileServerLocallyProven(
        _ snapshot: FileTransferSnapshot,
        for ref: RemoteAgentRef
    ) -> Bool {
        guard getFileServerTestedLocally(for: ref) else { return false }
        guard let stored = defaults.string(forKey: Constants.fileServerTestedLocallyStampKey(for: ref)),
              !stored.isEmpty else { return false }
        return stored == snapshot.localProofStamp
    }

    /// Persist a ref's locally-tested flag AND the identity stamp of the server
    /// the pass was measured against. App Groups ONLY — never KVS, never a
    /// change notification (pure bookkeeping; no UI reads it live). Set true at
    /// the two staged-test pass sites (Settings + Diagnostics, both of which
    /// reach here through `commitFileTransferConfig` /
    /// `commitFileTransferVerdict`); cleared by "Forget file transfer" and by
    /// every other identity mutation, through `revokeFileTransferReadiness`.
    ///
    /// The stamp is read from the CURRENT persisted lane, which is correct
    /// because of where the callers sit: a commit hop writes the proven tuple
    /// BEFORE it records the proof, and the rotation-failure path restores a
    /// flag over a tuple that never changed. This is not a back-fill — nothing
    /// here reacts to a read; the stamp is only ever written at the moment a
    /// caller states that a test just passed against what is stored.
    ///
    /// A lane with no URL or no credential yields no snapshot and therefore no
    /// stamp, and the key is REMOVED rather than left stale: an unstampable
    /// proof is an unproven one, and half a proof must never outlive the pass it
    /// belonged to.
    func setFileServerTestedLocally(_ tested: Bool, for ref: RemoteAgentRef) {
        ensureFileServerTestedLocallySeeded()
        let stampKey = Constants.fileServerTestedLocallyStampKey(for: ref)
        if tested {
            defaults.set(true, forKey: Constants.fileServerTestedLocallyKey(for: ref))
            if let stamp = fileTransferSnapshot(for: ref)?.localProofStamp {
                defaults.set(stamp, forKey: stampKey)
            } else {
                defaults.removeObject(forKey: stampKey)
            }
        } else {
            defaults.removeObject(forKey: Constants.fileServerTestedLocallyKey(for: ref))
            defaults.removeObject(forKey: stampKey)
        }
    }

    /// Last DEFINITIVE silent folder-probe revision for `ref` (nil = never).
    /// App Groups only — see `Constants.fileServerFolderProbeRevisionKey`.
    func getFolderProbeRevision(for ref: RemoteAgentRef) -> Int? {
        defaults.object(forKey: Constants.fileServerFolderProbeRevisionKey(for: ref)) as? Int
    }

    /// Record a DEFINITIVE silent folder-probe outcome at the current
    /// algorithm revision. App Groups only, no notification.
    func setFolderProbeRevision(_ revision: Int, for ref: RemoteAgentRef) {
        defaults.set(revision, forKey: Constants.fileServerFolderProbeRevisionKey(for: ref))
    }

    /// Last silent folder-probe ATTEMPT for `ref` (nil = never). App Groups
    /// only — backoff seed, see `Constants.fileServerFolderProbeAttemptKey`.
    func getFolderProbeAttempt(for ref: RemoteAgentRef) -> Date? {
        guard let raw = defaults.object(forKey: Constants.fileServerFolderProbeAttemptKey(for: ref)) as? Double else {
            return nil
        }
        return Date(timeIntervalSince1970: raw)
    }

    /// Record a silent folder-probe attempt (any outcome). App Groups only.
    func setFolderProbeAttempt(_ date: Date, for ref: RemoteAgentRef) {
        defaults.set(date.timeIntervalSince1970, forKey: Constants.fileServerFolderProbeAttemptKey(for: ref))
    }

    /// The SINGLE source of truth for which file-server key families the
    /// inbound KVS mirror + cold-launch hydration sync. Shared by
    /// `handleICloudChange` and `performInitialSync` so the two passes can
    /// never drift (a key added to one list but not the other would sync on
    /// live changes yet be missing on a fresh install, or vice versa).
    /// NEVER widen to a blanket `fileServer.` scan: `certFingerprint.` is a
    /// per-device pin (an optional tightening on top of system trust, never
    /// synced), `keepImagesInline.` is the retired legacy bool, and
    /// `testedLocally.`/`testedLocallyStamp.`/`folderProbeRevision.`/
    /// `folderProbeAttempt.` are device-local probe provenance — all
    /// mirror-banned. `testedLocallyStamp.` is the sharpest of them: it is the
    /// evidence that binds a local proof to the server it was measured against,
    /// so mirroring one in would hand this device a peer's proof for a host it
    /// has never opened a connection to — the exact arming this stamp exists to
    /// refuse.
    ///
    /// `autoDeliver.` and `filenamePolicy.` ARE mirrored. They are per-gateway
    /// PROPERTIES — a decision about the gateway, like `imageHistory.policy.` —
    /// and a user (later, a policy layer) who forbids automatic delivery on one
    /// device means it on all of them; a permission that applied only where it
    /// was typed would be worthless as a policy. They are not device-local
    /// provenance, which is the one thing this list bans.
    private static let fileServerMirroredStringPrefixes = [
        "fileServer.url.", Constants.fileServerFilenamePolicyKeyPrefix
    ]
    private static let fileServerMirroredBoolPrefixes = [
        "fileServer.available.", "fileServer.folderCapable.",
        // SYNCED, like `folderCapable` and unlike `testedLocally`: whether a
        // host answers `PROPFIND` does not depend on which of the user's
        // devices asked, so a second device must not have to re-measure it
        // before it stops claiming file return works. Named through the
        // constant rather than re-spelled, so the key and its sync
        // registration cannot drift apart — a key in one and not the other
        // syncs on live changes but is missing on a fresh install, or the
        // reverse, and neither shows up until a second device disagrees.
        Constants.fileServerReturnCapableKeyPrefix,
        Constants.fileServerAutoDeliverKeyPrefix
    ]

    /// Read a ref's "the file server can list a collection" verdict.
    ///
    /// ABSENT READS TRUE, and the default is the load-bearing half of this
    /// accessor. The flag is a NARROWING the app applies only on a structural
    /// `405`/`501` (see `FileTransferTestResult.returnCapable`), so "no stored
    /// value" is the absence of evidence, not evidence of absence. Defaulting
    /// false would silently demote every existing install that has not re-run a
    /// Test Connection since this key shipped — telling users with perfectly
    /// capable servers that files cannot come back, and switching off wrist file
    /// return across a whole paired watch, on the strength of a key nobody ever
    /// wrote. The failure mode of the true default is bounded and self-correcting
    /// in the opposite direction: the lane over-claims until the first staged
    /// test measures it for real. The per-dispatch witness is NOT a second
    /// author here and cannot be — it asks about a collection that by
    /// construction does not exist, where a `405`/`501` describes the route
    /// rather than the method.
    func getFileServerReturnCapable(for ref: RemoteAgentRef) -> Bool {
        (defaults.object(forKey: Constants.fileServerReturnCapableKey(for: ref)) as? Bool) ?? true
    }

    /// Persist a ref's return-capability verdict. Dual-writes App Groups +
    /// iCloud KVS (same reason `setFileServerFolderCapable` does — it is a fact
    /// about the server, not about this device) and posts
    /// `.settingsDidChangeRemotely`.
    func setFileServerReturnCapable(_ capable: Bool, for ref: RemoteAgentRef) {
        let key = Constants.fileServerReturnCapableKey(for: ref)
        defaults.set(capable, forKey: key)
        iCloudStore.set(capable, forKey: key)
        postSettingsDidChangeRemotely()
    }

    /// What a commit hop does to the stored return-capability verdict.
    ///
    /// THREE OPERATIONS, NOT `Bool?`, because "leave it alone" and "forget it"
    /// are different instructions and a nil that meant the first silently did
    /// the wrong thing for the second: a lane repointed at a NEW server kept the
    /// OLD server's `false`, so a replacement that lists folders perfectly would
    /// have gone on being displayed — and couriered to the wrist — as
    /// uploads-only until someone re-ran a Test Connection. An identity change
    /// invalidates a verdict; an unsettled probe does not.
    enum ReturnCapabilityWrite: Sendable {
        /// Leave whatever is stored. For a probe that settled nothing: the flag
        /// narrows and widens on proof, and "no proof" is not proof either way.
        case preserve
        /// Remove the key so it reads UNKNOWN (which resolves capable). For an
        /// identity change — the verdict described a different server.
        case resetToUnknown
        /// A settled verdict measured against exactly this tuple.
        case set(Bool)
    }

    /// Apply a `ReturnCapabilityWrite` to both stores. Private and
    /// notification-free: every caller is a commit hop that posts exactly once.
    private func writeReturnCapability(_ write: ReturnCapabilityWrite, for ref: RemoteAgentRef) {
        let key = Constants.fileServerReturnCapableKey(for: ref)
        switch write {
        case .preserve:
            break
        case .resetToUnknown:
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        case .set(let capable):
            defaults.set(capable, forKey: key)
            iCloudStore.set(capable, forKey: key)
        }
    }

    /// Revoke a ref's file-transfer READINESS as one actor-level operation —
    /// the single choke point every config-identity mutation (URL save,
    /// pairing import, credential regeneration, Forget) calls BEFORE writing
    /// the new config value. Ordering is load-bearing: `available=false`
    /// dual-writes FIRST so the revocation reaches iCloud KVS no later than
    /// the new config — no peer may assemble new-config + stale-Ready.
    /// Also forfeits this device's local test proof (`testedLocally` and its
    /// identity stamp) and clears the silent-probe markers: a changed identity
    /// makes both the proof and any recorded probe verdict meaningless for the
    /// NEW server —
    /// a surviving `folderProbeRevision` would permanently disarm the silent
    /// re-probe against the replacement server. A future mutation site that
    /// calls this cannot recreate the stale-verdict bug by construction.
    func revokeFileTransferReadiness(for ref: RemoteAgentRef) {
        // FIRST, ahead of the two setters that post: the listing verdict dies
        // with the identity, and it must — it is the one file-lane fact that
        // gets DISPLAYED and COURIERED TO THE WRIST, so a rotated credential or
        // a repointed URL keeping the old server's "uploads only" would state a
        // limitation of a server that is no longer there. Removed rather than
        // set true: unknown is the truth. Ordering matters because an observer
        // woken by the notification below must not read the stale verdict back.
        writeReturnCapability(.resetToUnknown, for: ref)
        setFileTransferAvailable(false, for: ref)
        setFileServerTestedLocally(false, for: ref)
        clearFolderProbeMarkers(for: ref)
    }

    /// Drop a ref's silent-probe bookkeeping (revision marker + attempt
    /// timestamp) so the next launch's refresher may probe again. Called by
    /// `revokeFileTransferReadiness` (identity changed) and by the staged
    /// Test-Connection persist sites (a fresh staged verdict supersedes any
    /// recorded silent-probe outcome — re-arming lets the upgrade-only probe
    /// correct a transiently-flaky staged nested-probe on the next launch).
    func clearFolderProbeMarkers(for ref: RemoteAgentRef) {
        defaults.removeObject(forKey: Constants.fileServerFolderProbeRevisionKey(for: ref))
        defaults.removeObject(forKey: Constants.fileServerFolderProbeAttemptKey(for: ref))
    }

    /// In-process latch for the one-time `testedLocally` seed (mirrors the
    /// migration-latch pattern, e.g. `didAttemptRemoteAgentMigration`).
    private var didAttemptTestedLocallySeed = false

    /// ONE-TIME migration seed: before the inbound KVS mirror existed, a local
    /// `fileServer.available.<suffix> == true` could ONLY have been written by
    /// a passing staged Test Connection on THIS device — so mark those refs
    /// locally tested. MUST run before the mirror's first `fileServer.available`
    /// write into defaults (callers: `handleICloudChange`, `performInitialSync`,
    /// the `testedLocally` accessors), or a synced-only peer would be
    /// misclassified as locally tested. Scans the raw defaults dictionary
    /// rather than enumerating refs so stale suffixes (deleted customs) seed
    /// too — harmless, and complete.
    ///
    /// WHAT IT CAN AND CANNOT PROVE. It proves the SLOT was tested here: that
    /// is a real fact, and the pairing export reads it. It cannot prove WHICH
    /// server was tested — the evidence it reconstructs from is a bare boolean,
    /// and no stamp can be recovered from it. So the seed deliberately writes no
    /// `testedLocallyStamp.`, and a seeded ref arms no silent probe until a Test
    /// Connection measures a server and stamps it. Writing a stamp here would
    /// mean stamping whatever lane is configured at seed time as though the old
    /// pass had been measured against it, which is a guess dressed as proof.
    private func ensureFileServerTestedLocallySeeded() {
        if didAttemptTestedLocallySeed { return }
        didAttemptTestedLocallySeed = true
        guard !defaults.bool(forKey: Constants.fileServerTestedLocallySeededKey) else { return }

        let availablePrefix = "fileServer.available."
        let testedPrefix = "fileServer.testedLocally."
        for (key, value) in defaults.dictionaryRepresentation()
        where key.hasPrefix(availablePrefix) && (value as? Bool) == true {
            let suffix = String(key.dropFirst(availablePrefix.count))
            defaults.set(true, forKey: testedPrefix + suffix)
        }
        defaults.set(true, forKey: Constants.fileServerTestedLocallySeededKey)
    }

    /// Read a ref's image-history policy. Default `.recent` when unset. LAZY
    /// MIGRATION: new key absent + legacy "keep all prior images inline" bool
    /// (`fileServerKeepImagesInlineKey`) `true` → `.all` (the bool's exact
    /// semantics). Deliberately NO write-through: an un-updated device keeps
    /// writing the legacy bool, and both resolve identically until the user
    /// touches the new picker — then the new key wins everywhere it syncs.
    func getImageHistoryPolicy(for ref: RemoteAgentRef) -> ImageHistoryPolicy {
        if let raw = defaults.string(forKey: Constants.imageHistoryPolicyKey(for: ref)) {
            return ImageHistoryPolicy.from(rawValue: raw)
        }
        if (defaults.object(forKey: Constants.fileServerKeepImagesInlineKey(for: ref)) as? Bool) == true {
            return .all
        }
        return .default
    }

    /// Persist a ref's image-history policy. ALWAYS writes the raw value —
    /// even `.default` — so an explicit picker choice overrides the lazy
    /// legacy-bool migration above (removing the key would let a stale legacy
    /// `true` resurrect `.all`). Dual-writes App Groups + iCloud KVS so the
    /// policy is consistent across the user's devices (inbound mirror:
    /// `handleICloudChange` prefix-scan) and posts `.settingsDidChangeRemotely`.
    func setImageHistoryPolicy(_ policy: ImageHistoryPolicy, for ref: RemoteAgentRef) {
        let key = Constants.imageHistoryPolicyKey(for: ref)
        defaults.set(policy.rawValue, forKey: key)
        iCloudStore.set(policy.rawValue, forKey: key)
        postSettingsDidChangeRemotely()
    }

    /// Commit a full file-transfer tuple transition — URL + pin + (optionally)
    /// folder capability + availability — in ONE actor hop with NO suspension
    /// points, then post ONE settings-changed notification. This is the ONLY
    /// safe way to change the tuple together with readiness: separate setter
    /// calls suspend between writes, so a concurrent `fileTransferSnapshot`
    /// could observe a Ready lane carrying a half-written (mixed old/new)
    /// tuple. `folderCapable` nil = leave the stored flag untouched (no real
    /// probe signal — see `runFileTransferTest`'s capability rules).
    ///
    /// The hop also carries `revokeFileTransferReadiness`'s doctrine for an
    /// identity change: local test proof (`testedLocally` and its identity
    /// stamp) FOLLOWS the availability being committed — an `available: true`
    /// commit is only ever a carried staged pass earned on THIS device against
    /// exactly this tuple, and an `available: false` commit is an unproven tuple
    /// whose old proof must not survive onto the new identity. The
    /// silent-probe markers re-arm either way (an identity change orphans a
    /// recorded silent verdict; a carried pass is a fresh staged verdict that
    /// supersedes one).
    ///
    /// `autoDeliver` / `filenamePolicy` are nil-means-unchanged, exactly like
    /// `folderCapable`: a config save carries them only when the caller is
    /// changing them, and the whole tuple still lands in ONE actor hop.
    func commitFileTransferConfig(
        url: URL,
        pin: String?,
        folderCapable: Bool?,
        returnCapable: ReturnCapabilityWrite = .resetToUnknown,
        available: Bool,
        autoDeliver: Bool? = nil,
        filenamePolicy: String? = nil,
        for ref: RemoteAgentRef
    ) {
        // Write fence (see `setRemoteAgentURL(_:)`) — this method writes the
        // file-server URL key DIRECTLY rather than through `setFileServerURL`,
        // so it needs the guard itself. Refusing before ANY write leaves the old
        // URL/pin/capability/availability as one complete, consistent tuple —
        // the same no-half-state outcome the ordering below is built around.
        // Unreachable from the two real callers (both pre-validate), which is
        // the point: it is a backstop, not a user-facing path.
        guard EndpointURLPolicy.isAdmissible(url) else { return }
        // The ONE storage-side writer that commits URL and pin as a TUPLE, so it
        // is the one place a pin fence belongs on the write side. There is
        // deliberately no per-setter fence: `setFileServerURL` and
        // `setFileServerCertFingerprint` are two writes in a caller-chosen order,
        // so a guard in either one refuses half a change and commits the other —
        // a half-state, and worse than either whole outcome. Do not "fix" that
        // by adding one.
        guard pin == nil || !EndpointURLPolicy.pinCannotApply(to: url) else { return }

        // Fail-closed durability order for a mid-write crash: a NOT-available
        // commit revokes availability BEFORE the tuple lands (a crash leaves
        // old-tuple + false — honest), an available commit flips it true only
        // AFTER the tuple that pass proved (a crash leaves new-tuple + false —
        // honest). No durable state can pair Ready with a tuple the staged
        // test didn't prove. A COMPLETED hop flushes its KVS batch as one
        // unit, so peers see tuple + readiness together.
        let availKey = Constants.fileTransferAvailableKey(for: ref)
        if !available {
            defaults.set(false, forKey: availKey)
            iCloudStore.set(false, forKey: availKey)
        }

        let urlKey = Constants.fileServerURLKey(for: ref)
        defaults.set(url.absoluteString, forKey: urlKey)
        iCloudStore.set(url.absoluteString, forKey: urlKey)

        let pinKey = Constants.fileServerCertFingerprintKey(for: ref)
        if let pin, !pin.isEmpty {
            defaults.set(pin.lowercased(), forKey: pinKey)
        } else {
            defaults.removeObject(forKey: pinKey)
        }

        if let folderCapable {
            let capKey = Constants.fileServerFolderCapableKey(for: ref)
            defaults.set(folderCapable, forKey: capKey)
            iCloudStore.set(folderCapable, forKey: capKey)
        }

        // Before the availability flip, for the same no-half-state reason. The
        // DEFAULT here is `.resetToUnknown`, the opposite of the verdict hop's:
        // this method commits a TUPLE, and a tuple change is exactly the event
        // that makes an old server's listing verdict meaningless. A caller
        // carrying a pass earned against precisely this tuple says `.set`.
        writeReturnCapability(returnCapable, for: ref)

        // Before the availability flip, for the same reason `folderCapable` is:
        // no durable state may pair Ready with a delivery policy the commit
        // hadn't landed yet.
        writeFileDeliveryPolicy(autoDeliver: autoDeliver, filenamePolicy: filenamePolicy, for: ref)

        if available {
            defaults.set(true, forKey: availKey)
            iCloudStore.set(true, forKey: availKey)
        }

        // LAST, and after every tuple write above: the proof is stamped with the
        // identity of the lane as it stands at this instant, so it must be taken
        // once the new URL, pin and credential are all in place. Stamping before
        // the tuple landed would bind a pass to the server being replaced, which
        // is the same lie as not stamping at all.
        setFileServerTestedLocally(available, for: ref)
        clearFolderProbeMarkers(for: ref)

        postSettingsDidChangeRemotely()
    }

    private func matchesFileServerBaseline(
        for ref: RemoteAgentRef, savedURL: String?, savedPin: String?
    ) -> Bool {
        getFileServerURL(for: ref)?.absoluteString == savedURL
            && (getFileServerCertFingerprint(for: ref) ?? "") == (savedPin ?? "")
    }

    /// Do not give an editor that still shows a previous configuration
    /// the password of its replacement. A new draft may have no saved URL.
    func fileServerCredentialForProbe(
        for ref: RemoteAgentRef, savedURL: String?, savedPin: String?
    ) -> String? {
        guard matchesFileServerBaseline(for: ref, savedURL: savedURL, savedPin: savedPin) else { return nil }
        return getFileServerCredential(for: ref)
    }

    /// No suspension between identifying the server and recording its verdict.
    /// Reuse the normal commit so every readiness/capability field and its one
    /// settings notification stay identical to the existing test behavior.
    func commitFileTestResultIfCurrent(
        _ result: FileTransferTestResult,
        for ref: RemoteAgentRef,
        expected: FileTransferSnapshot
    ) -> Bool {
        guard let current = fileTransferSnapshot(for: ref),
              current.identitySignature == expected.identitySignature else { return false }
        commitStagedFileTransferResult(result, for: ref)
        return true
    }

    enum FileDraftSave: Sendable {
        case stale
        case saved(ready: Bool)
    }

    /// Saving an edited destination can carry a test pass only for the
    /// password actually tested. A different window or iCloud Keychain can
    /// change it without advancing this editor's local generation counter.
    func saveFileTransferDraft(
        url: URL, pin: String?, for ref: RemoteAgentRef,
        savedURL: String?, savedPin: String?,
        verdict: FileTransferTestResult?, testedIdentity: String?
    ) -> FileDraftSave {
        // Saving a stale draft must not reattach the replacement's password
        // to an older URL, even with readiness switched off.
        guard matchesFileServerBaseline(for: ref, savedURL: savedURL, savedPin: savedPin) else {
            return .stale
        }
        let passed = verdict?.success == true
        if passed {
            guard let testedIdentity, let credential = getFileServerCredential(for: ref) else { return .stale }
            let candidate = FileTransferSnapshot(
                baseURL: url, username: Constants.fileServerUsername, credential: credential,
                certFingerprintHex: pin, available: false, folderCapable: true
            )
            guard candidate.identitySignature == testedIdentity else { return .stale }
        }
        let listing = passed ? verdict?.settledReturnCapability : nil
        commitFileTransferConfig(
            url: url, pin: pin, folderCapable: passed ? verdict?.folderCapable : nil,
            returnCapable: listing.map { .set($0) } ?? .resetToUnknown,
            available: passed, for: ref
        )
        return .saved(ready: passed)
    }

    /// Commit a staged-test VERDICT for the persisted tuple — capability +
    /// availability — in ONE actor hop, one notification. Same rationale as
    /// `commitFileTransferConfig`: two separate setter hops let a snapshot see
    /// `available == true` paired with a stale `folderCapable`. Capability is
    /// written BEFORE availability so even a mid-crash can't durably pair
    /// `available=true` with a stale default-true capability.
    ///
    /// A PASSING verdict is by definition a staged Test Connection that ran on
    /// THIS device against the persisted tuple — so the same hop records the
    /// device-local proof (`testedLocally` plus the identity stamp of that very
    /// tuple, together arming the upgrade-only silent probes; a synced-only peer
    /// stays disarmed, and so does a device whose slot a peer later repoints)
    /// and re-arms the silent-probe markers (a fresh staged verdict supersedes
    /// any recorded silent outcome). Nothing here writes the tuple, so the
    /// stamp taken here describes exactly the lane the test just ran against.
    /// A FAILING verdict leaves the proof untouched: the tuple's identity didn't
    /// change, and the probe the proof arms never touches availability.
    func commitFileTransferVerdict(
        available: Bool,
        folderCapable: Bool?,
        returnCapable: ReturnCapabilityWrite = .preserve,
        autoDeliver: Bool? = nil,
        filenamePolicy: String? = nil,
        for ref: RemoteAgentRef
    ) {
        if let folderCapable {
            let capKey = Constants.fileServerFolderCapableKey(for: ref)
            defaults.set(folderCapable, forKey: capKey)
            iCloudStore.set(folderCapable, forKey: capKey)
        }
        // In the SAME hop as the availability it qualifies: a snapshot taken
        // between two loose writes would report a lane that is Ready and — by
        // the stale flag — able to return files, which is the exact sentence the
        // user must not be shown. A staged test never RESETS this (its tuple is
        // unchanged, so an old verdict still describes the same server); it
        // either states a settled one or preserves.
        writeReturnCapability(returnCapable, for: ref)
        writeFileDeliveryPolicy(autoDeliver: autoDeliver, filenamePolicy: filenamePolicy, for: ref)
        let availKey = Constants.fileTransferAvailableKey(for: ref)
        defaults.set(available, forKey: availKey)
        iCloudStore.set(available, forKey: availKey)
        if available {
            setFileServerTestedLocally(true, for: ref)
            clearFolderProbeMarkers(for: ref)
        }
        postSettingsDidChangeRemotely()
    }

    /// Commit everything a STAGED TEST RESULT durably concludes about `ref`'s
    /// lane — readiness, folder capability and the listing verdict — in the one
    /// hop above.
    ///
    /// THE SINGLE COMMIT POINT FOR A STAGED TEST, whichever screen ran it. Two
    /// screens offer that test (the gateway's File transfer page and Settings ▸
    /// Diagnostics) against the identical `FileServerClient.runConnectionTest`,
    /// and while each spelled its own persistence they drifted: Diagnostics
    /// wrote readiness and folder capability but never the listing verdict, so a
    /// user who tested a listing-less server from Diagnostics got a lane that
    /// silently stopped naming output folders while every badge stayed green.
    /// A caller passes the RESULT, not a set of flags, so there is no longer a
    /// place to forget one.
    ///
    /// Callers own the two things that are theirs: proving the result still
    /// describes the persisted tuple (a verdict for a lane that moved while the
    /// probe was in flight must be binned, not committed), and refreshing
    /// whatever published mirror their screen renders.
    func commitStagedFileTransferResult(
        _ result: FileTransferTestResult,
        for ref: RemoteAgentRef
    ) {
        commitFileTransferVerdict(
            available: result.success,
            // Only on a full pass. The nested probe runs only after the read
            // stage passes, so on any earlier failure `result.folderCapable` is
            // the optimistic init default and must not overwrite a
            // previously-probed false.
            folderCapable: result.success ? result.folderCapable : nil,
            returnCapable: result.returnCapabilityWrite,
            for: ref
        )
    }

    /// Commit a ref's DELIVERY POLICY — the auto-deliver permission and the
    /// filename policy — in ONE actor hop, one notification. The entry point for
    /// a policy change that is not part of a config save or a staged verdict
    /// (there is no UI for it yet; a later policy layer is what will call it).
    ///
    /// Deliberately NOT two per-key setters. Both fields ride
    /// `FileTransferSnapshot`, so a dispatch that read between two loose hops
    /// could observe one field's new value paired with the other's old one —
    /// the same class of half-state `commitFileTransferConfig` and
    /// `commitFileTransferVerdict` exist to prevent. Nil means unchanged, so a
    /// caller changing one field cannot silently reset the other.
    func commitFileDeliveryPolicy(
        autoDeliver: Bool? = nil,
        filenamePolicy: String? = nil,
        for ref: RemoteAgentRef
    ) {
        writeFileDeliveryPolicy(autoDeliver: autoDeliver, filenamePolicy: filenamePolicy, for: ref)
        postSettingsDidChangeRemotely()
    }

    /// Dual-write whichever delivery-policy fields the caller supplied. Private
    /// and notification-free: it is the shared body of the three commit hops
    /// above, and every one of them posts exactly once. An unrecognised
    /// `filenamePolicy` is refused rather than stored — a value no build
    /// understands would sync to every device and resolve to the default
    /// everywhere anyway, so storing it only creates a lie in the store.
    private func writeFileDeliveryPolicy(
        autoDeliver: Bool?,
        filenamePolicy: String?,
        for ref: RemoteAgentRef
    ) {
        if let autoDeliver {
            let key = Constants.fileServerAutoDeliverKey(for: ref)
            defaults.set(autoDeliver, forKey: key)
            iCloudStore.set(autoDeliver, forKey: key)
        }
        if let filenamePolicy, Self.fileServerFilenamePolicies.contains(filenamePolicy) {
            let key = Constants.fileServerFilenamePolicyKey(for: ref)
            defaults.set(filenamePolicy, forKey: key)
            iCloudStore.set(filenamePolicy, forKey: key)
        }
    }

    /// Atomic file-server snapshot for a ref. Single actor hop — mirrors
    /// `remoteAgentSnapshot(for:)`. Returns nil when the URL OR the credential
    /// is missing (both are hard-required to talk to the file-server; either
    /// absent is `.fileTransferNotConfigured` territory). Cert fingerprint and
    /// the available flag are independently optional.
    func fileTransferSnapshot(for ref: RemoteAgentRef) -> FileTransferSnapshot? {
        guard let url = getFileServerURL(for: ref),
              let credential = getFileServerCredential(for: ref) else {
            return nil
        }
        let certFingerprint = getFileServerCertFingerprint(for: ref)
        // Same read fence as `remoteAgentSnapshot(for:)`, for the same reason and
        // with the same treatment — see that method for why the pin+http pair is
        // refused rather than honoured with the pin dropped.
        if certFingerprint != nil, EndpointURLPolicy.pinCannotApply(to: url) {
            return nil
        }
        return FileTransferSnapshot(
            baseURL: url,
            username: Constants.fileServerUsername,
            credential: credential,
            certFingerprintHex: certFingerprint,
            available: getFileTransferAvailable(for: ref),
            folderCapable: getFileServerFolderCapable(for: ref),
            returnCapable: getFileServerReturnCapable(for: ref),
            autoDeliver: getFileServerAutoDeliver(for: ref),
            filenamePolicy: getFileServerFilenamePolicy(for: ref)
        )
    }

    /// Snapshot ONLY when file transfer is READY (the staged Test Connection
    /// passed — `available`). Staging / routing / promotion / readiness call
    /// sites use THIS, so a saved-but-failed (or saved-untested) server routes
    /// like "not set up" instead of receiving uploads. Operational paths on
    /// already-uploaded blobs (download, orphan DELETE, retry probe, the upload
    /// executor) keep `fileTransferSnapshot(for:)` — a failed re-test must never
    /// brick access to files already on the user's server.
    func fileTransferReadySnapshot(for ref: RemoteAgentRef) -> FileTransferSnapshot? {
        guard let snapshot = fileTransferSnapshot(for: ref), snapshot.available else { return nil }
        return snapshot
    }

    // MARK: - Remote Agent — Default-Backend Pointer (multi-gateway)

    /// Returns the default backend a freshly-minted conversation binds to.
    /// **DEVICE-LOCAL:** reads App Groups `defaults` ONLY (no iCloud-KVS
    /// fallback — see `defaultRemoteAgentRef()`), then
    /// `Constants.remoteAgentDefaultBackendDefault` (`.openclaw`). An unknown
    /// stored raw value (forward-compat) falls through to the default. Runs the
    /// migrations first so a just-migrated single-slot install reports its prior
    /// backend as default. NOTE: a back-compat forwarder, only consulted by
    /// `setDefaultRemoteAgentBackend`'s no-op guard — it is a plain stored read
    /// and deliberately performs none of the repair `resolveDefaultGateway()`
    /// does. Prefer the ref reader, and `resolveDefaultGateway()` above that.
    func defaultRemoteAgentBackend() -> RemoteAgentBackend {
        #if DEBUG
        if QAMode.isActive {
            return QAMode.defaultBackend
        }
        #endif
        ensureKeychainMigrated()
        ensureRemoteAgentMigrated()
        ensureDefaultBackendDeviceLocalMigrated()
        // DEVICE-LOCAL: App-Group only. No iCloud-KVS read fallback (a late KVS
        // write from another device must NOT re-globalize this device's default).
        if let local = defaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey),
           let backend = RemoteAgentBackend(rawValue: local) {
            return backend
        }
        return Constants.remoteAgentDefaultBackendDefault
    }

    /// Set the default backend (DEVICE-LOCAL — App Groups only, no iCloud KVS).
    /// Posts `.settingsDidChangeRemotely`. Does NOT clear the
    /// active-conversation pointer (the ref-typed `setDefaultRemoteAgentRef` is
    /// the user-facing re-point that clears; this forwarder is used by the
    /// per-backend migration, which must not sever capture continuity).
    ///
    /// The no-op guard compares the RAW STORED STRING, for the same reason
    /// `setDefaultRemoteAgentRef`'s does: "no pointer stored" is a REAL state
    /// (`.selectionRequired`), and `defaultRemoteAgentBackend()` cannot express
    /// it — it answers `Constants.remoteAgentDefaultBackendDefault` when the slot
    /// is empty. Guarding against that answer silently swallows the one write
    /// that matters, promoting a legacy single-slot install whose backend IS the
    /// fallback: the migration would report success while the slot stayed empty.
    /// Runs no migrations of its own — deliberately, because its one production
    /// caller IS a migration, and re-entering the migration ladder from inside it
    /// would ask the device-local seed to judge send-ability against slots this
    /// pass has not finished copying.
    func setDefaultRemoteAgentBackend(_ newBackend: RemoteAgentBackend) {
        guard newBackend.rawValue != defaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey) else {
            return
        }
        defaults.set(newBackend.rawValue, forKey: Constants.remoteAgentDefaultBackendKVSKey)
        postSettingsDidChangeRemotely()
    }

    // MARK: - Default gateway resolution

    /// The pointer AS STORED — parse, no repair, no writes.
    ///
    /// "What is stored" and "what should route" are different questions, and
    /// answering the first with `defaultRemoteAgentRef()` is a bug generator:
    /// that reader drops a dangling custom and can adopt a survivor, so any
    /// guard consulting it mutates the value it is guarding.
    /// `storedDefaultBuiltInIfDefined()` already reads raw for this exact reason.
    private func storedDefaultRef() -> RemoteAgentRef? {
        defaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey)
            .flatMap(RemoteAgentRef.init(rawString:))
    }

    /// The stored default pointer exactly as written — no repair, no migration, no
    /// adoption, no writes. For readers that must REPORT the pointer without ever
    /// touching it (the share-targets snapshot writer). Everything that decides
    /// where a turn goes keeps using `resolveDefaultGateway()`.
    func storedDefaultRemoteAgentRefRaw() -> RemoteAgentRef? { storedDefaultRef() }

    /// Whether the Keychain is PROVEN readable right now — the discriminator
    /// that makes every repair in this file blackout-safe.
    ///
    /// WHY IT IS NEEDED AT ALL: `isRemoteAgentSendable` returns true for a
    /// KEYLESS gateway on its URL alone, with no Keychain query, so a non-empty
    /// `configuredRemoteAgentRefs()` is NOT proof the device is unlocked. Before
    /// first unlock a user with five `.bearer` gateways and one keyless one reads
    /// as "exactly one configured" — and adopting there is precisely the failure
    /// `GatewayGate.swift` names.
    ///
    /// FREE PROOF ONLY: a ref that is already SEND-ABLE and is not keyless must
    /// have returned a non-empty token inside `isRemoteAgentSendable`, and the
    /// auth-scheme slot is a plain defaults/KVS read — so this costs nothing
    /// beyond reads the caller already paid for. There is deliberately no
    /// second-chance scan: that would be a `SecItem` query per ref on a warm
    /// path, and `isPendingBearerCandidate` now carries the safety such a scan
    /// was reaching for. `false` means "unproven", never "closed", and every
    /// caller takes its non-destructive arm.
    private func isKeychainProvenReadable(configured: [RemoteAgentRef]) -> Bool {
        configured.contains { getRemoteAgentAuthScheme(for: $0) != .none }
    }

    /// Whether `ref` meets every non-Keychain requirement and is waiting only on
    /// a token that does not read back — i.e. `isRemoteAgentSendable` minus its
    /// final token step. A ref like this is one iCloud-Keychain delivery away
    /// from being configured, so a roster that contains one is NOT yet a roster
    /// we may count.
    ///
    /// Deliberately NARROWER than "no other gateway classifies `.incomplete`": it
    /// reads only URL + required model + scheme + token, so a stray auth-scheme
    /// slot from an abandoned save cannot satisfy it, and it never consults
    /// evidence classes. (An `.incomplete` gate would also read account-wide
    /// state through `rawStoredString`'s KVS fallback, so ONE abandoned setup on
    /// ANY device would block adoption here forever. Do not re-propose it.)
    ///
    /// ACCEPTED COST: a user who really did delete their default's token keeps a
    /// permanently pending candidate, so automatic adoption never fires for them
    /// and they are asked to pick instead. That degrades to one tap, never to a
    /// dead end.
    private func isPendingBearerCandidate(_ ref: RemoteAgentRef) -> Bool {
        guard getRemoteAgentURL(for: ref) != nil else { return false }
        if case .builtin(let backend) = ref,
           RemoteAgentBackendRegistry.lookup(id: backend).requiresModel,
           (getRemoteAgentModel(for: ref) ?? "").isEmpty { return false }
        guard getRemoteAgentAuthScheme(for: ref).requiresToken else { return false }
        return (getRemoteAgentToken(for: ref) ?? "").isEmpty
    }

    /// Whether any ref OTHER than `survivor` is one token away from working.
    /// Scanned over built-ins plus roster customs — INCLUDING a broken stored
    /// pointer, which is exactly the ref most likely to be waiting on a token
    /// that has not synced.
    ///
    /// Proving one token readable proves the Keychain is OPEN; it never proves
    /// the Keychain has finished DELIVERING. On a reinstall where one gateway's
    /// URL arrived over KVS but only another's token arrived over the iCloud
    /// Keychain, the first is a pending bearer candidate, adoption is refused,
    /// nothing is persisted, and the verdict is the loud one the user can fix in
    /// one tap.
    private func hasPendingBearerCandidate(excluding survivor: RemoteAgentRef) -> Bool {
        allKnownRemoteAgentRefs().contains { $0 != survivor && isPendingBearerCandidate($0) }
    }

    /// Every ref this device could possibly hold state for, in the same stable
    /// order the picker renders: built-ins in `allCases` order, then roster
    /// customs.
    private func allKnownRemoteAgentRefs() -> [RemoteAgentRef] {
        RemoteAgentBackend.allCases.map(RemoteAgentRef.builtin)
            + customGateways().map { .custom($0.id) }
    }

    /// Whether ANY half-finished setup residue exists — a pure defaults/KVS scan
    /// for a stored URL, auth-scheme, model or cert-pin slot on any built-in or
    /// roster custom. No Keychain read anywhere on this path.
    ///
    /// Reads the RAW URL SLOT, never `getRemoteAgentURL(for:)`: a fixed-endpoint
    /// built-in (OpenRouter) is handed its app-fixed descriptor URL
    /// unconditionally, so asking the typed getter would report residue on a
    /// device that has never been touched, and every fresh install would read as
    /// half-configured forever. The same trap is documented on
    /// `partiallyConfiguredRemoteAgentRefs()`.
    private func hasAnyRawSetupResidue() -> Bool {
        allKnownRemoteAgentRefs().contains { ref in
            rawStoredString(Constants.remoteAgentURLKey(for: ref)) != nil
                || rawStoredString(Constants.remoteAgentAuthSchemeKey(for: ref)) != nil
                || rawStoredString(Constants.remoteAgentModelKey(for: ref)) != nil
                || rawStoredString(Constants.remoteAgentCertFingerprintKey(for: ref)) != nil
        }
    }

    /// Display name for a ref, resolved against the live badge roster (which
    /// unions RETIRED customs, so a default parked on a forgotten custom still
    /// resolves to its real name instead of a UUID). Never derived from a URL.
    private func displayName(for ref: RemoteAgentRef) -> String {
        RemoteAgentRefMetadata.displayName(for: ref, customs: gatewayBadgeRoster())
    }

    /// Ref-based default pointer (built-in OR custom). **DEVICE-LOCAL:** reads
    /// App Groups `defaults` ONLY (no iCloud-KVS fallback — the default does not
    /// sync). Reuses the SAME `remoteAgentDefaultBackendKVSKey` — a built-in
    /// ref's `rawString` == its raw value, so legacy installs parse unchanged
    /// (migration-free).
    ///
    /// **THIS IS A COMPATIBILITY PROJECTION**, for display and for the roughly
    /// sixteen legacy holders (CarPlay, the menu bar, the Watch broadcast
    /// composer, three view models, two conversation views, `SharedInboxRouting`)
    /// that need a ref and nothing more. It CAN return a ref the resolution
    /// FORBIDS sending on: `.defaultUnavailable` projects to the broken ref so nothing
    /// is silently rerouted, and `.selectionRequired` projects to the built-in
    /// fallback so those holders have a non-optional value.
    ///
    /// Any lane that MINTS must switch on `resolveDefaultGateway()` or
    /// `newChatPickerSnapshot().resolution` instead — or, when switching is
    /// awkward, read `defaultRemoteAgentRefIfSendable()`.
    func defaultRemoteAgentRef() -> RemoteAgentRef { resolveDefaultGateway().ref }

    /// The default ref ONLY when it can actually take a turn — the fail-closed
    /// reader for anything that cannot conveniently switch on the whole
    /// resolution.
    func defaultRemoteAgentRefIfSendable() -> RemoteAgentRef? {
        let resolution = resolveDefaultGateway()
        return resolution.canSend ? resolution.ref : nil
    }

    /// Resolve the device-local "Default for new chats", repairing it only where
    /// the repair is unambiguous, and REPORTING which of eight situations was
    /// found. `DefaultGatewayResolution` documents what each verdict obliges a
    /// surface to do.
    ///
    /// COST: the happy path is three defaults reads (the pointer, plus the park
    /// marker's two-key comparison) plus one `configuredRemoteAgentRefs()` pass,
    /// whose per-ref reads are ordered cheapest-first and short-circuit.
    /// `remoteAgentInventory()` is never called
    /// from this path — its own doc calls it the cold-path classifier that costs
    /// a `SecItem` query per ref, and this function runs on window appear,
    /// conversation open, menu-bar arm, CarPlay, share-target and every headless
    /// mint.
    ///
    /// Adoption is IDEMPOTENT — a second call takes the fast path — so a repair
    /// produces at most one `.settingsDidChangeRemotely` post. For that reason,
    /// never call this from inside a handler for that same notification.
    func resolveDefaultGateway() -> DefaultGatewayResolution {
        resolveDefaultGateway(configured: nil, repairing: true)
    }

    /// The SAME verdict, computed without performing any repair — for callers
    /// that only want to READ the standing, and specifically for the ones the
    /// doc above forbids from calling `resolveDefaultGateway()`.
    ///
    /// `KeyArrivalMonitor` is why this exists. It probes on a background timer
    /// and from a `.settingsDidChangeRemotely` handler, which is exactly the
    /// call site the repairing entry point rules out: a poll would otherwise be
    /// able to adopt a default, drop a dangling pointer, or bootstrap one, and
    /// then post the very notification whose handler triggered it. A monitor
    /// whose header promises "nothing is logged or persisted" must not be the
    /// thing that rewrites the user's default.
    ///
    /// The verdict is otherwise IDENTICAL — the repair arms return the same
    /// cases they would have returned, they simply do not write. That matters
    /// for the probe: a device whose single working gateway is about to be
    /// adopted reads as `.adopted` (nothing is waiting on a secret) either way,
    /// so suppressing the write cannot change the polling decision. The next
    /// ordinary resolve from a real surface performs the repair.
    func defaultGatewayVerdictWithoutRepair() -> DefaultGatewayResolution {
        resolveDefaultGateway(configured: nil, repairing: false)
    }

    /// The resolver core. `configured` is supplied by `newChatPickerSnapshot()`,
    /// which needs the array it publishes and the array the verdict was
    /// classified against to be literally the same value rather than two reads.
    ///
    /// `repairing: false` computes the verdict and writes NOTHING (see
    /// `defaultGatewayVerdictWithoutRepair`). The one-shot migrations still run:
    /// they are prerequisites for reading the right slots at all, they are
    /// idempotent, and by the time any non-repairing caller exists the app has
    /// long since run them from launch.
    ///
    /// ORDERING CONSTRAINT: on the no-argument path the dangling-custom drop must
    /// still run BEFORE the configured pass, so the pass never classifies against
    /// a pointer this call is about to delete. The pre-computed path accepts that
    /// the array was sampled a few statements earlier in the SAME actor turn with
    /// no suspension in between — which is the property that actually matters.
    private func resolveDefaultGateway(configured precomputed: [RemoteAgentRef]?,
                                       repairing: Bool) -> DefaultGatewayResolution {
        #if DEBUG
        // A QA rig's gateways are synthetic and complete by construction, and
        // `-ConduckQADefaultBackend` is authoritative — nothing below may
        // second-guess it or write to the founder's real App Group.
        if QAMode.isActive { return .usable(.builtin(QAMode.defaultBackend)) }
        #endif
        ensureKeychainMigrated()
        ensureRemoteAgentMigrated()
        ensureDefaultBackendDeviceLocalMigrated()

        // DEVICE-LOCAL: App-Group only. No iCloud-KVS read fallback (a late KVS
        // write from another device must NOT re-globalize this device's default).
        var stored = storedDefaultRef()

        // DANGLING CUSTOM DROP. Only a CUSTOM can dangle, because only a custom
        // can stop existing; a built-in with nothing behind it is a legitimate
        // "set this up" pointer, and `deleteCustomGateway` deliberately parks the
        // pointer on one so the user CHOOSES their next gateway rather than
        // inheriting one.
        //
        // Keyed on EVIDENCE, never on send-ability: evidence is App-Group-backed
        // and a locked Keychain cannot fake it absent, so a pre-first-unlock read
        // can never delete a pointer that has no undo. The send-ability predicate
        // fails CLOSED on a nil token, and nil means "no token OR the Keychain
        // read failed".
        if let ref = stored, !ref.isBuiltin, !hasStoredRemoteAgentEvidence(ref) {
            if repairing {
                defaults.removeObject(forKey: Constants.remoteAgentDefaultBackendKVSKey)
            }
            stored = nil
        }

        // ONE computation, threaded through every branch below and out into
        // `newChatPickerSnapshot()`. Two reads could classify against two
        // different moments.
        let configured = precomputed ?? configuredRemoteAgentRefs()

        // Asked HERE, on every resolve, for two reasons. It rides out inside the
        // `.defaultUnavailable` verdict, so no consumer can hold the verdict without
        // the flag. And it is also where the marker RETIRES — the check clears
        // it once the pointer joins `configured` — so keeping it on the common
        // path means a placeholder that became a working gateway stops reading
        // as a placeholder at the first resolve rather than at the first
        // new-chat picker. Ordered after the dangling-custom drop, so it can
        // never compare against a pointer this call is about to delete.
        let pointerIsParked = isDefaultPointerParked(configured: configured)

        // FAST PATH — membership of the CONFIGURED SET, not a bare
        // `isRemoteAgentSendable` call: a custom the user retired from the roster
        // can still be sendable by its surviving slots, and it must never be
        // treated as a live default.
        if let ref = stored, configured.contains(ref) { return .usable(ref) }

        // A plan-inactive definition is still a saved gateway, including while
        // StoreKit is verifying a cold launch. The availability filter must not
        // make an otherwise healthy default look forgotten and permanently adopt
        // OpenRouter (the exempt survivor), or clear its active conversation.
        let activation = gatewayActivationState()
        let hasInactiveSavedGateways = activation.savedRefs != activation.activeRefs
        if let ref = stored, activation.savedRefs.contains(ref), !activation.permits(ref) {
            return .defaultUnavailable(pointer: ref, candidates: configured,
                                       pointerIsParked: pointerIsParked)
        }

        if configured.isEmpty {
            return zeroConfiguredVerdict(
                pointer: stored ?? .builtin(Constants.remoteAgentDefaultBackendDefault)
            )
        }

        let keychainReadable = isKeychainProvenReadable(configured: configured)

        if let broken = stored {
            // HAZARD — the pointer might not really be broken. With readability
            // unproven we cannot tell a dead default from a locked one, and
            // accusing a healthy default is a lie told by a locked device.
            if !keychainReadable,
               getRemoteAgentAuthScheme(for: broken) != .none,
               hasStoredRemoteAgentEvidence(broken) {
                return .readingUnreliable(pointer: broken)
            }
            if !hasInactiveSavedGateways,
               configured.count == 1, let only = configured.first, keychainReadable,
               !hasPendingBearerCandidate(excluding: only) {
                if repairing { adoptDefault(only, replacing: broken) }
                return .adopted(ref: only, replacing: broken)
            }
            return .defaultUnavailable(pointer: broken, candidates: configured,
                                  pointerIsParked: pointerIsParked)
        }

        // NO STORED POINTER. Adopting a single working gateway overrides no user
        // choice — there is none stored — so it is silent. Anything less certain
        // is handed back to the user: a pointer the device invented is
        // indistinguishable from one the user chose, and only the user can tell
        // them apart. PERSIST NOTHING on the `.selectionRequired` arm.
        if !hasInactiveSavedGateways,
           configured.count == 1, let only = configured.first, keychainReadable,
           !hasPendingBearerCandidate(excluding: only) {
            if repairing {
                defaults.set(only.rawString, forKey: Constants.remoteAgentDefaultBackendKVSKey)
            }
            return .bootstrapped(only)
        }
        return .selectionRequired(candidates: configured)
    }

    /// Zero gateways can send. Split for REPORTING only — every arm leaves the
    /// stored pointer exactly where it was, because zero-configured is the one
    /// reading a Keychain blackout can manufacture out of a healthy device.
    ///
    /// FREE ALGEBRA: with `configured` empty, any ref that clears every
    /// non-Keychain requirement necessarily has an unreadable or absent token — a
    /// readable one would have made it sendable — so `isPendingBearerCandidate`
    /// is settled here by its pure defaults/KVS half. A truly fresh install has
    /// no such ref, its URL guard short-circuits before any Keychain query, and
    /// the verdict is the honest `.nothingConfigured` at zero `SecItem` cost.
    private func zeroConfiguredVerdict(pointer: RemoteAgentRef) -> DefaultGatewayResolution {
        if allKnownRemoteAgentRefs().contains(where: isPendingBearerCandidate) {
            return .readingUnreliable(pointer: pointer)
        }
        return hasAnyRawSetupResidue()
            ? .setupUnfinished(pointer: pointer)
            : .nothingConfigured(pointer: pointer)
    }

    // MARK: - Default-gateway adoption record (App Group ONLY — never iCloud KVS)

    /// Persist an adoption and record it, in that order.
    ///
    /// Reuses `setDefaultRemoteAgentRef` so adoption inherits the documented
    /// programmatic re-point semantics (clears the active-conversation pointer so
    /// the next headless capture mints fresh on the adopted gateway; leaves the
    /// sticky last-used pointer alone) instead of re-deriving them. Deliberately
    /// does NOT post — the setter already did, via `clearActiveConversation()`.
    private func adoptDefault(_ adopted: RemoteAgentRef, replacing previous: RemoteAgentRef) {
        // Names captured BEFORE the write, while the roster still describes both.
        let notice = DefaultGatewayAdoptionNotice(
            adoptedRef: adopted, adoptedName: displayName(for: adopted),
            previousRef: previous, previousName: displayName(for: previous)
        )
        setDefaultRemoteAgentRef(adopted)
        #if DEBUG
        // A QA run must not leave a notice sitting in the real App Group.
        if QAMode.isActive { return }
        #endif
        if let data = try? JSONEncoder().encode(notice) {
            defaults.set(data, forKey: Constants.remoteAgentAdoptedDefaultNoticeKey)
        }
    }

    /// The pending repair notice, WITHOUT clearing it.
    ///
    /// Durable rather than in-memory because adoption usually happens in a
    /// headless process the user never looks at, and the screen that will tell
    /// them runs minutes later in a different one.
    ///
    /// Peek-only on purpose: several surfaces may legitimately describe the same
    /// repair, and each dismissal is idempotent — a read-and-clear primitive
    /// would let whichever screen happened to render first swallow it.
    func pendingDefaultAdoptionNotice() -> DefaultGatewayAdoptionNotice? {
        guard let data = defaults.data(forKey: Constants.remoteAgentAdoptedDefaultNoticeKey) else {
            return nil
        }
        return try? JSONDecoder().decode(DefaultGatewayAdoptionNotice.self, from: data)
    }

    /// The user has seen the repair, or has made the question moot. Idempotent.
    func acknowledgeDefaultAdoptionNotice() {
        defaults.removeObject(forKey: Constants.remoteAgentAdoptedDefaultNoticeKey)
    }

    /// Set the ref-based default pointer (built-in OR custom), DEVICE-LOCAL —
    /// App Groups only, NO iCloud KVS write (each device owns its default).
    /// No-op when unchanged.
    ///
    /// This is the PROGRAMMATIC re-point — the Forget fallbacks and the
    /// first-gateway bootstrap. It deliberately leaves the sticky last-used
    /// pointer alone: those callers are the app choosing a default on the user's
    /// behalf, and the gateway the user last worked on may be a different,
    /// still-configured one that they never asked to give up. When the USER picks
    /// a default, call `applyUserChosenDefault` instead.
    ///
    /// The no-op guard compares the RAW STORED STRING, for two reasons and the
    /// first is load-bearing:
    ///
    ///   - `resolveDefaultGateway()` CALLS THIS METHOD to persist an adoption, so
    ///     a guard that resolved would re-enter the resolver.
    ///   - "Is the stored pointer already this ref?" is the question this guard
    ///     actually asks. Against a RESOLVED value, setting a ref the resolver
    ///     merely INFERRED reads as unchanged — so the pointer is never written
    ///     down and `clearActiveConversation()` never runs, leaving a Forget
    ///     fallback with a live pointer into the forgotten gateway's thread.
    func setDefaultRemoteAgentRef(_ newRef: RemoteAgentRef) {
        guard newRef.rawString != defaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey) else {
            return
        }
        defaults.set(newRef.rawString, forKey: Constants.remoteAgentDefaultBackendKVSKey)
        // Re-pointing the default gateway switches THIS DEVICE's HEADLESS captures
        // (Action Button / macOS menu bar / CarPlay seed / Watch-if-following) to
        // the new gateway IMMEDIATELY: clear THIS device's active-conversation
        // pointer so the next capture mints a FRESH thread on `newRef` instead of
        // continuing the prior thread on its OLD bound gateway under
        // `SessionContinuationPolicy` (≤30 min). LOCAL-ONLY clear now — there is
        // no remote propagation (the default no longer syncs), so other devices
        // keep their own default + pointer. The guard above means this only fires
        // on an ACTUAL change. `clearActiveConversation()` also posts
        // `.settingsDidChangeRemotely`, so no separate post is needed here.
        clearActiveConversation()
    }

    /// The USER picked a default in the chooser. One actor turn, three effects.
    ///
    /// Distinct from `setDefaultRemoteAgentRef` because only a deliberate choice
    /// retires the sticky last-used pointer. The programmatic re-points (Forget
    /// fallback, first-gateway bootstrap) must NOT, or forgetting gateway A would
    /// silently discard a last-used naming a perfectly healthy gateway B.
    ///
    /// Both remaining steps run even when the chosen ref EQUALS the stored default:
    ///
    ///   - the clear, because a user whose setting looks ignored re-taps the
    ///     gateway already checked, and that gesture has to work;
    ///   - the post, because it is the only thing that makes the surfaces re-seed.
    ///     Without it the re-tap clears storage and nothing re-reads it — on macOS
    ///     `selectedRef` and `pendingNewConversationRef` would both stay on the
    ///     retired gateway and the very next send would mint there, so the setting
    ///     would be not merely ignored-looking but actually ignored.
    ///
    /// This is THE canonical user-choice writer — any UI where the USER picks a
    /// default calls it.
    ///
    /// `changed` reads the RAW stored string for the same reason the setter's
    /// guard does, plus one of its own: asking the resolver here would let a
    /// redundant re-tap trigger an ADOPTION as a side effect of merely being
    /// observed. And `changed` must describe exactly the fact the setter's guard
    /// tests, or the two can disagree about whether a post is owed.
    func applyUserChosenDefault(_ newRef: RemoteAgentRef) {
        clearLastUsedRemoteAgentRef()
        // Whatever the pointer becomes, it is now the user's own. The by-value
        // comparison covers every ref they could pick except the one the app
        // parked; clearing outright covers that one too.
        defaults.removeObject(forKey: Constants.remoteAgentParkedDefaultRefKey)
        // The user has just made the choice themselves — an announcement that the
        // app made one on their behalf is now stale news about a pointer that is
        // gone.
        acknowledgeDefaultAdoptionNotice()
        let changed = newRef.rawString != defaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey)
        // Posts `.settingsDidChangeRemotely` itself, via `clearActiveConversation()`.
        setDefaultRemoteAgentRef(newRef)
        if !changed { postSettingsDidChangeRemotely() }
    }

    /// Re-point the default after `ref` was forgotten. THE single rule; both the
    /// custom path (`deleteCustomGateway`) and the built-in path
    /// (`GatewayForget`) call it so they cannot drift.
    ///
    /// Parking the pointer on a built-in exists so the user CHOOSES their next
    /// gateway rather than inheriting one — but with a SINGLE survivor there is
    /// nothing to choose between, and parking dead-ends every picker-less lane
    /// (Action Button / CarPlay / the wrist) on a gateway with nothing behind it
    /// while one gateway works fine. The park's own objection was SILENCE: this
    /// adoption is announced, records the gateway it replaced, and is one tap
    /// from being undone. With two or more survivors the park holds unchanged,
    /// and the blackout arm is non-destructive by construction.
    ///
    /// `hasPendingBearerCandidate(excluding:)` can still see the forgotten ref
    /// while its slots are mid-wipe; that is acceptable, because it fails toward
    /// asking rather than guessing.
    func repointDefaultAfterForget(of ref: RemoteAgentRef) {
        guard storedDefaultRef() == ref else { return }
        let survivors = configuredRemoteAgentRefs().filter { $0 != ref }
        if survivors.count == 1, let only = survivors.first,
           isKeychainProvenReadable(configured: survivors),
           !hasPendingBearerCandidate(excluding: only) {
            // Names the DELETED gateway, which is why the adoption happens HERE
            // and is not left to the next resolve — by then the roster no longer
            // describes it.
            adoptDefault(only, replacing: ref)
        } else {
            let fallback = survivors.first(where: { $0.isBuiltin })
                ?? .builtin(Constants.remoteAgentDefaultBackendDefault)
            setDefaultRemoteAgentRef(fallback)
            // Record WHO parked it. The park is a placeholder, not a choice, and
            // a surface that called this gateway "your default AI" would blame
            // the user for a pointer the app wrote one step after they forgot a
            // different one. Written AFTER the setter, which is the only writer
            // that could disagree about the value.
            defaults.set(fallback.rawString, forKey: Constants.remoteAgentParkedDefaultRefKey)
        }
    }

    /// Whether the stored default pointer is one the APP parked rather than one
    /// the user chose. Compared BY VALUE against the pointer, so any later
    /// re-point answers false without anything having to remember to clear the
    /// marker; an absent marker is the user's own choice.
    ///
    /// A park has a SECOND exit, and it is the one the user is actually steered
    /// towards: every surface that speaks about a parked pointer says the
    /// gateway is not set up here, and finishing that setup writes no pointer at
    /// all. So membership of `configured` retires the marker outright. Cleared
    /// rather than merely reported false, because a gateway that can send must
    /// not read as a placeholder again if it later breaks.
    ///
    /// THAT EXIT IS SEND-ABILITY, NOT INTENT, and the distinction is real: this
    /// pointer becomes configured the moment a URL and a token exist for it, and
    /// both can arrive with nothing typed on this device — gateway definitions
    /// sync, and an iCloud Keychain token finishes downloading. An unattended
    /// sync can therefore retire the marker. That is deliberate. The marker's
    /// only job is to stop a REFUSAL from naming a gateway nobody picked, and a
    /// pointer that can send produces no refusal to name anything in. The
    /// alternative — a marker only an explicit pick can clear — would leave a
    /// working default labelled "Not chosen yet" indefinitely, on a device where
    /// every capture lands on it. The one exit that does imply intent is
    /// `applyUserChosenDefault`, which clears the marker outright.
    ///
    /// I3: `configured` is fail-closed, so an unreadable Keychain reports no
    /// membership and the marker STANDS. That is the safe direction — keeping a
    /// placeholder costs the user an unnamed sentence, while dropping it on a
    /// blackout would let a later surface blame them by name for a pointer they
    /// never chose.
    ///
    /// - Parameter configured: the set the caller's snapshot was classified
    ///   against, so the marker and the verdict describe one instant.
    private func isDefaultPointerParked(configured: [RemoteAgentRef]) -> Bool {
        guard let parked = defaults.string(forKey: Constants.remoteAgentParkedDefaultRefKey),
              parked == defaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey) else {
            return false
        }
        if let ref = RemoteAgentRef(rawString: parked), configured.contains(ref) {
            defaults.removeObject(forKey: Constants.remoteAgentParkedDefaultRefKey)
            return false
        }
        return true
    }

    // MARK: - Apple Watch default override (App-Group ONLY — never iCloud KVS)

    /// The Watch-specific default override, or `nil` = "Follow iPhone". Stored
    /// App-Group-LOCAL on the iPhone — NEVER iCloud KVS (it must not leak to
    /// iPad/Mac, which own their own device-local defaults).
    ///
    /// **SELF-HEALS BY IGNORING, NOT REMOVING** — the policy
    /// `lastUsedRemoteAgentRef()` documents, for the same reason. An override
    /// whose gateway is not currently send-able is reported absent, which is all
    /// the broadcast envelope needs: a ref that never leaves this method never
    /// reaches the wire, so the Watch still cannot inherit a not-configured
    /// default. The stored string stays.
    ///
    /// Deleting it here would be irreversible and wrong. `configuredRemoteAgentRefs()`
    /// fails CLOSED on an unreadable Keychain — the reading on a device restored
    /// from backup before iCloud Keychain has delivered — and this override is
    /// App-Group-only, never synced, and recreated by nothing. One blackout would
    /// therefore reroute every wrist capture to the phone's default permanently.
    /// Retaining the string instead lets the override return by itself the moment
    /// the token lands. Intent-driven removals stay at their sources, where the
    /// user really did ask: `GatewayForget` calls
    /// `clearWatchDefaultOverrideIfPointing(at:)` for EITHER kind of ref, and
    /// `deleteCustomGateway` clears it eagerly for the custom path it also serves
    /// from the Settings row delete.
    func watchDefaultOverrideRef() -> RemoteAgentRef? {
        guard let raw = defaults.string(forKey: Constants.remoteAgentWatchDefaultBackendKey),
              let ref = RemoteAgentRef(rawString: raw),
              configuredRemoteAgentRefs().contains(ref) else {
            return nil
        }
        return ref
    }

    /// Set (`ref`) or clear (`nil` = "Follow iPhone") the Watch default override.
    /// Posts `.settingsDidChangeRemotely` so `PhoneSessionManager` re-broadcasts
    /// the new Watch-effective default to the wrist. App-Group only — never KVS.
    func setWatchDefaultOverrideRef(_ newRef: RemoteAgentRef?) {
        let current = defaults.string(forKey: Constants.remoteAgentWatchDefaultBackendKey)
        let next = newRef?.rawString
        guard next != current else { return }
        if let next {
            defaults.set(next, forKey: Constants.remoteAgentWatchDefaultBackendKey)
        } else {
            defaults.removeObject(forKey: Constants.remoteAgentWatchDefaultBackendKey)
        }
        postSettingsDidChangeRemotely()
    }

    /// The ref half of `watchEffectiveDefault()`, for readers that only need to
    /// know where the wrist points. Courier sites want both halves and call
    /// `watchEffectiveDefault()` instead.
    func watchEffectiveDefaultRef() -> RemoteAgentRef {
        watchEffectiveDefault().ref
    }

    /// The default the WATCH uses for headless captures — the override (iff still
    /// configured) else the iPhone's device-local default — AND whether it is a
    /// gateway the user actually CHOSE. Resolved in one pass so the two can never
    /// describe different moments. Both halves ride the broadcast envelope, in
    /// its `defaultBackendRef` and `defaultBackendChosen` slots.
    ///
    /// Resolving the phone's default here CAN adopt, and that is intended — the
    /// wrist should follow a healed default. The notice stays on the phone, where
    /// the repair happened and where there is a screen to describe it.
    ///
    /// Do NOT change what the ref is for a broken default. Leaving the broken ref
    /// here means the wrist refuses honestly rather than being silently rerouted
    /// to a gateway the user never picked.
    ///
    /// `chosen` is false for the two states where no gateway was picked, and it
    /// rides the envelope's `defaultBackendChosen` slot because the ref slot
    /// cannot carry the distinction:
    ///
    /// - `.selectionRequired`, where the ref is the compatibility projection
    ///   rather than a stored pointer. The projected fallback may itself be
    ///   configured, and a wrist that read it as chosen would send every headless
    ///   capture to a gateway the user never picked — sealing each conversation
    ///   to it (I1).
    /// - a PARKED pointer, which the app wrote one step after the user forgot a
    ///   different gateway. It is stored, so it looks like a choice, but nobody
    ///   made it; the wrist speaks its name in a refusal, and naming a
    ///   placeholder blames the user for a decision they never took. False here
    ///   routes the wrist to the same unnamed sentence the phone, CarPlay and
    ///   the headless lanes use.
    ///
    /// A Watch-specific override IS a choice, so it answers true unconditionally.
    func watchEffectiveDefault() -> (ref: RemoteAgentRef, chosen: Bool) {
        if let override = watchDefaultOverrideRef() { return (override, true) }
        let resolution = resolveDefaultGateway()
        if case .selectionRequired = resolution { return (resolution.ref, false) }
        return (resolution.ref, !resolution.pointerIsParked)
    }

    // MARK: - Last-used gateway (App-Group ONLY — never iCloud KVS)

    /// The gateway the most recent conversation on THIS device was started on, or
    /// `nil` for "none yet". Seeds the new-chat picker ahead of the device-local
    /// default, so a new chat continues where the last one left off.
    ///
    /// **A HINT, NEVER A ROUTING AUTHORITY.** The two picker seeds validate the
    /// result against the configured roster before displaying it, and a send always
    /// routes on the conversation's own sealed `backend`. A half-configured ref
    /// (URL but no token) is therefore returned deliberately — the seed site is
    /// what rejects it. Do not hand this to anything that dispatches.
    ///
    /// **SELF-HEALS BY IGNORING, NOT REMOVING.** A ref with no stored evidence is
    /// reported absent, but the stored string is left alone. Removing it buys
    /// nothing — the pointer is rewritten on every accepted mint, and the seed site
    /// range-checks it anyway — while a restored backup whose gateway URL is still
    /// downloading from iCloud KVS reads as evidence-free on first launch and would
    /// lose the pointer permanently, never recovering once KVS lands.
    /// `watchDefaultOverrideRef()` holds the same line for the same reason — a
    /// ref withheld from the broadcast envelope never reaches the wire, so
    /// reporting it absent already protects the wrist without erasing anything.
    /// Intent-driven removals happen at their source instead: `clearRemoteAgent`,
    /// `setDefaultRemoteAgentRef`, and a confirmed inbound deletion.
    ///
    /// Evidence, not `configuredRemoteAgentRefs().contains`, for the same reason
    /// `defaultRemoteAgentRef()` uses it: the configured predicate fails closed on
    /// an unreadable Keychain, which would report every gateway gone before first
    /// unlock.
    func lastUsedRemoteAgentRef() -> RemoteAgentRef? {
        #if DEBUG
        // QA runs must not inherit a pre-selection from whatever the founder last
        // used, or `-ConduckQADefaultBackend` stops being authoritative. This
        // short-circuit is the getter's ONLY difference from the shared reader —
        // the inbound-KVS handler deliberately skips it, because a peer's Forget
        // must still retire the founder's real pointer during a QA run.
        if QAMode.isActive { return nil }
        #endif
        return storedLastUsedRefIfEvidenced()
    }

    /// The stored last-used ref, or `nil` when it is absent, unparseable, or has no
    /// evidence behind it. Shared by `lastUsedRemoteAgentRef()` and the inbound-KVS
    /// peer-Forget check so the two can never disagree about what a live pointer is.
    ///
    /// NO built-in exemption — the OPPOSITE of `defaultRemoteAgentRef()`. That
    /// exemption exists because `deleteCustomGateway` deliberately re-points the
    /// default AT a built-in, so a fresh built-in pointer must survive having no
    /// evidence yet. Nothing ever re-points last-used, so an evidence-free built-in
    /// is simply a stale suggestion for a gateway the user has since forgotten —
    /// and built-in refs are reused on reconfiguration, so honouring it could
    /// pre-select a ref that now means a completely different server.
    private func storedLastUsedRefIfEvidenced() -> RemoteAgentRef? {
        guard let raw = defaults.string(forKey: Constants.remoteAgentLastUsedBackendKey),
              let ref = RemoteAgentRef(rawString: raw),
              hasStoredRemoteAgentEvidence(ref) else {
            return nil
        }
        return ref
    }

    /// Record the gateway a conversation was just started on. Called ONLY from the
    /// two picker-bearing mint paths, and only once the turn is locally accepted.
    ///
    /// Does NOT post `.settingsDidChangeRemotely` — unlike its sibling
    /// `setWatchDefaultOverrideRef`, whose post exists to re-broadcast to the wrist.
    /// The omission is deliberate: this fires on every first send, and a post here
    /// would kick a roster refresh each time (the macOS refresh has no
    /// conversation guard, so it would churn the picker mid-thread).
    func setLastUsedRemoteAgentRef(_ newRef: RemoteAgentRef) {
        #if DEBUG
        if QAMode.isActive { return }
        #endif
        let next = newRef.rawString
        guard next != defaults.string(forKey: Constants.remoteAgentLastUsedBackendKey) else { return }
        defaults.set(next, forKey: Constants.remoteAgentLastUsedBackendKey)
    }

    /// Drop the last-used pointer. Called where the user has made a fresh statement
    /// of gateway intent that supersedes it — choosing a default, forgetting a
    /// gateway — and on a CONFIRMED inbound deletion. Never on ambiguous absence;
    /// that is `lastUsedRemoteAgentRef()`'s ignore-but-retain policy.
    func clearLastUsedRemoteAgentRef() {
        #if DEBUG
        // Guarded like the getter and setter: a QA-mode default choice, Forget, or
        // inbound mirror must not delete the real App-Group pointer.
        if QAMode.isActive { return }
        #endif
        defaults.removeObject(forKey: Constants.remoteAgentLastUsedBackendKey)
    }

    /// Clear a last-used pointer that names `ref`, leaving any other value intact.
    /// For deletion events, which invalidate only their own gateway.
    func clearLastUsedRemoteAgentRefIfPointing(at ref: RemoteAgentRef) {
        guard defaults.string(forKey: Constants.remoteAgentLastUsedBackendKey) == ref.rawString else { return }
        clearLastUsedRemoteAgentRef()
    }

    /// Clear a Watch default override that names `ref`, leaving any other value
    /// intact. The intent-driven removal `watchDefaultOverrideRef()` deliberately
    /// withholds: that reader ignores-but-retains, because a fail-closed verdict
    /// on an unreadable Keychain is not evidence the user wants the override
    /// gone. A Forget is.
    ///
    /// BUILT-IN refs are what make this load-bearing. `openclaw` / `hermes` /
    /// `openrouter` are stable, REUSED strings, so an override left behind by a
    /// forgotten built-in comes back to life the moment the user sets that lane
    /// up again — pointing at whatever server they configure next — and every
    /// wrist capture silently follows it. `deleteCustomGateway` owns the same
    /// clear for the custom branch, where it must also cover the Settings-row
    /// delete.
    func clearWatchDefaultOverrideIfPointing(at ref: RemoteAgentRef) {
        guard defaults.string(forKey: Constants.remoteAgentWatchDefaultBackendKey) == ref.rawString else { return }
        setWatchDefaultOverrideRef(nil)
    }

    /// Everything the new-chat gateway picker needs, read in ONE actor turn.
    ///
    /// The values MUST describe one moment. Read separately, each `await` is a
    /// suspension the picker can be re-seeded across: a refresh could sample the
    /// default, suspend, have Settings re-point it and clear last-used underneath,
    /// then resume and seed the value it read before the change — which the next
    /// send would seal. Resolving can also WRITE (an adoption, the silent
    /// single-gateway bootstrap, or the retirement of a park marker whose
    /// gateway can send again), so the reads are not even side-effect-free —
    /// another reason they must be sampled together.
    ///
    /// Mirrors `remoteAgentSnapshot()` / `activeSTTSnapshot()`. Every component
    /// call is synchronous and actor-isolated, so this composes with no interior
    /// suspension and no reentrancy.
    ///
    /// The configured set is computed ONCE and handed to the resolver, so
    /// `configuredRefs` and the array the verdict was classified against are
    /// literally the same value rather than two reads. `defaultRef` is exactly
    /// `resolution.ref`, kept as its own field so the existing seed ladder and
    /// its callers are untouched.
    func newChatPickerSnapshot() -> NewChatPickerSnapshot {
        let configured = configuredRemoteAgentRefs()
        let resolution = resolveDefaultGateway(configured: configured, repairing: true)
        return NewChatPickerSnapshot(
            configuredRefs: configured,
            badgeRoster: gatewayBadgeRoster(),
            defaultRef: resolution.ref,
            lastUsedRef: lastUsedRemoteAgentRef(),
            resolution: resolution,
            pendingAdoptionNotice: pendingDefaultAdoptionNotice()
        )
    }

    // MARK: - Apple Watch session-policy override (App-Group ONLY — never iCloud KVS)

    /// Whether the user explicitly forgot their LAST gateway on this device —
    /// the sole authority for broadcasting a Watch teardown
    /// (`Constants.remoteAgentUserClearedAllKey` carries the full rationale for
    /// why an empty configured set is not that authority).
    func userClearedAllGateways() -> Bool {
        defaults.bool(forKey: Constants.remoteAgentUserClearedAllKey)
    }

    /// Arm (`true`, at the Forget site) or disarm (`false`, once gateways exist
    /// again) the teardown latch. App-Group only — never iCloud KVS.
    ///
    /// Posts `.settingsDidChangeRemotely` so `PhoneSessionManager` re-broadcasts:
    /// arming the latch is the whole delivery mechanism for a teardown, so it
    /// has to schedule the broadcast itself rather than depend on a neighbouring
    /// statement at the Forget site happening to post. Every sibling override
    /// setter posts for the same reason.
    func setUserClearedAllGateways(_ on: Bool) {
        guard on != userClearedAllGateways() else { return }
        if on {
            defaults.set(true, forKey: Constants.remoteAgentUserClearedAllKey)
        } else {
            defaults.removeObject(forKey: Constants.remoteAgentUserClearedAllKey)
        }
        postSettingsDidChangeRemotely()
    }

    /// The Watch-specific `SessionContinuationPolicy` override, or `nil` =
    /// "Follow iPhone". Stored App-Group-LOCAL on the iPhone — NEVER iCloud KVS
    /// (it must not leak to iPad/Mac, which own their own per-device policy).
    /// No self-heal needed (unlike the gateway override): every persisted raw
    /// value is a valid enum case (unknown raw → nil = Follow iPhone, the
    /// forward-compat default). Mirrors `watchDefaultOverrideRef`.
    func watchSessionContinuationPolicyOverride() -> SessionContinuationPolicy? {
        guard let raw = defaults.string(forKey: Constants.watchSessionContinuationPolicyOverrideKey),
              let value = SessionContinuationPolicy(rawValue: raw) else {
            return nil
        }
        return value
    }

    /// Set (`value`) or clear (`nil` = "Follow iPhone") the Watch policy override.
    /// Posts `.settingsDidChangeRemotely` so `PhoneSessionManager` re-broadcasts
    /// the new Watch-effective policy to the wrist. App-Group only — never KVS.
    /// No-op when unchanged. Mirrors `setWatchDefaultOverrideRef`.
    func setWatchSessionContinuationPolicyOverride(_ value: SessionContinuationPolicy?) {
        let current = defaults.string(forKey: Constants.watchSessionContinuationPolicyOverrideKey)
        let next = value?.rawValue
        guard next != current else { return }
        if let next {
            defaults.set(next, forKey: Constants.watchSessionContinuationPolicyOverrideKey)
        } else {
            defaults.removeObject(forKey: Constants.watchSessionContinuationPolicyOverrideKey)
        }
        postSettingsDidChangeRemotely()
    }

    /// The `SessionContinuationPolicy` the WATCH should use for headless captures
    /// = the override if set, else the iPhone's device-local policy. This is the
    /// value that rides the broadcast envelope's `sessionPolicy` slot. Mirrors
    /// `watchEffectiveDefaultRef`.
    func watchEffectiveSessionContinuationPolicy() -> SessionContinuationPolicy {
        watchSessionContinuationPolicyOverride() ?? getSessionContinuationPolicy()
    }

    // MARK: - Custom Gateways — Registry (App-Group JSON + iCloud KVS)

    /// The custom-gateway roster as the UI/picker/router see it. In QA mode this
    /// also surfaces the in-memory `QAMode.customGatewayOverride` record (so the
    /// gateway list/picker/badge render a named custom on the unsigned sim);
    /// that phantom NEVER enters the write path (see `persistedCustomGateways`).
    func customGateways() -> [CustomGateway] {
        var list = persistedCustomGateways()
        #if DEBUG
        if QAMode.isActive, let override = QAMode.customGatewayOverride,
           !list.contains(where: { $0.id == override.gateway.id }) {
            list.append(override.gateway)
        }
        #endif
        return list
    }

    /// The persisted custom-gateway roster (id / name / model / badge). App
    /// Groups first (durable), iCloud KVS fallback (fresh device / reinstall) —
    /// same read order as `defaultRemoteAgentRef()`. Empty when none. The WRITE
    /// path (`upsertCustomGateway`/`deleteCustomGateway`) operates on THIS, never
    /// the QA-augmented `customGateways()`, so a QA phantom can't be persisted.
    /// The KVS arm is a cache READ, deliberately not behind `iCloudAvailable`:
    /// a nil ubiquity token (iCloud Drive off) does not stop KVS from syncing,
    /// and a fresh install on such a device must still see the roster.
    private func persistedCustomGateways() -> [CustomGateway] {
        if let data = defaults.data(forKey: Constants.customGatewaysRegistryKey),
           let list = try? JSONDecoder().decode([CustomGateway].self, from: data) {
            return list.map { Self.withAdmissibleDisplayName($0) }
        }
        #if DEBUG
        if iCloudSyncSuspendedForTesting { return [] }
        #endif
        if let data = iCloudStore.data(forKey: Constants.customGatewaysRegistryKey),
           let list = try? JSONDecoder().decode([CustomGateway].self, from: data) {
            return list.map { Self.withAdmissibleDisplayName($0) }
        }
        return []
    }

    /// Ceiling for a roster name this device did not type, counted in
    /// `Character`s — 3× the 40-CHARACTER bound `SettingsViewModel.saveRemoteAgent`
    /// truncates every local save to, so no name a Conduck build can persist is
    /// anywhere near it while a kilobyte of text arriving through a store is
    /// still trimmed.
    ///
    /// The unit matters: a grapheme cluster legitimately spans many scalars (a
    /// ZWJ emoji runs 4+, a Devanagari conjunct with a vowel sign the same), so
    /// 40 Characters of ordinary emoji, Devanagari or Thai already exceed 120
    /// SCALARS. A scalar ceiling here would therefore condemn names the app
    /// itself saved.
    private static let maxStoredGatewayNameCharacters = 120

    /// The roster record with a name a UI can safely render.
    ///
    /// A gateway definition reaches this device from iCloud KVS and from the
    /// Watch courier as well as from the editor, and only the pairing-import path
    /// validates what it carries. The name then goes to notification titles, list
    /// rows and VoiceOver labels, where a bidi override reorders the sentence
    /// around it and a control scalar forges extra lines.
    ///
    /// TWO RULES, because the two failures are not alike:
    ///
    ///  * A name carrying a RENDERING-CONTROL scalar falls back to the generic
    ///    fixed copy — the SAME label a gateway with no roster entry already
    ///    resolves to. Nothing of such a string can be salvaged, and no
    ///    legitimate name contains one.
    ///  * An OVER-LONG name is TRUNCATED, never replaced. Length alone is not
    ///    evidence of hostility, so a real name must survive the encounter.
    ///
    /// Either way the record is otherwise untouched. Dropping it would delete
    /// routing the user configured over a bad label, which is the worse failure:
    /// the conversations bound to that gateway would start refusing.
    ///
    /// The scalar scan reads `unicodeScalars`, NOT `Character` — a grapheme
    /// cluster hides a control scalar behind its base character (`"a\u{0000}"` is
    /// ONE `Character`), so a Character-level scan would pass the hostile string
    /// straight through. The denylist is deliberately the same one
    /// `PairingPayload` applies to an imported name; keep the two in step,
    /// because both strings end up in the same labels. The LENGTH rule counts
    /// `Character`s instead — the unit the local save's own cap uses and the unit
    /// a reader sees.
    ///
    /// The roster WRITE paths read through this resolver, so a correction also
    /// lands in storage the next time the roster is persisted for any reason —
    /// including a write triggered by an edit to a DIFFERENT gateway. That is why
    /// only the two cases above may rewrite a name: the string a hostile-scalar
    /// fallback replaces was never renderable, and no name this app can persist
    /// reaches the truncation bound.
    private static func withAdmissibleDisplayName(_ gateway: CustomGateway) -> CustomGateway {
        if gateway.name.unicodeScalars.contains(where: isDisplayHostileScalar) {
            var renamed = gateway
            renamed.name = RemoteAgentRefMetadata.genericCustomName
            return renamed
        }
        if gateway.name.count > maxStoredGatewayNameCharacters {
            var trimmed = gateway
            trimmed.name = String(gateway.name.prefix(maxStoredGatewayNameCharacters))
            return trimmed
        }
        return gateway
    }

    /// Scalars barred from a stored display string. A denylist of
    /// *rendering-control* scalars, never an allowlist of scripts — gateway names
    /// are legitimately non-ASCII, and over-rejecting them is the worse failure.
    private static func isDisplayHostileScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        // C0 controls + DEL + C1 controls: the ESC that starts an ANSI sequence
        // and the CR/LF that forge extra lines, plus the 8-bit form of the set.
        case 0x00...0x1F, 0x7F, 0x80...0x9F:
            return true
        // Bidi marks / embeddings / overrides / isolates. RLO in particular
        // reverses everything after it, so a hostile name can render as the one
        // the user expects — the classic display-spoof primitive.
        case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069:
            return true
        // LINE / PARAGRAPH SEPARATOR — break single-line labels the way LF does,
        // letting one name occupy several rendered rows.
        case 0x2028, 0x2029:
            return true
        default:
            return false
        }
    }

    /// One custom gateway by id, or nil if absent (deleted / never created).
    func customGateway(id: UUID) -> CustomGateway? {
        customGateways().first { $0.id == id }
    }

    /// The custom-gateway count (for the cap UI gate).
    func customGatewayCount() -> Int {
        customGateways().count
    }

    /// Live admission check. Reading never truncates or disables a roster that
    /// came from an older build or concurrent iCloud edits. Only a new saved
    /// definition consumes capacity; existing definitions can always be repaired.
    func canConfigureRemoteAgent(_ ref: RemoteAgentRef) -> Bool {
        if ref == .builtin(.openrouter) || proAccess().hasProAccess { return true }
        let state = gatewayActivationState()
        return state.savedRefs.contains(ref)
            || (!state.requiresSelection && state.activeRefs.count < Constants.maxConfiguredGateways)
    }

    func gatewayFreeSelection() -> GatewayFreeSelection? {
        let data = defaults.data(forKey: GatewayFreeSelection.storageKey)
            ?? iCloudStore.data(forKey: GatewayFreeSelection.storageKey)
        return data.flatMap { try? JSONDecoder().decode(GatewayFreeSelection.self, from: $0) }
    }

    func gatewayActivationState() -> GatewayActivationState {
        GatewayActivationState.resolve(savedRefs: remoteAgentInventory().allowanceRefs,
            selection: gatewayFreeSelection(), access: proAccess())
    }

    func isRemoteAgentActive(_ ref: RemoteAgentRef) -> Bool {
        let access = proAccess()
        if ref == .builtin(.openrouter) || access.hasProAccess { return true }
        let state = gatewayActivationState()
        // This answers plan access only; snapshot/auth validation separately
        // rejects an unknown or unconfigured destination.
        return state.savedRefs.count <= Constants.maxConfiguredGateways || state.permits(ref)
    }

    /// Selection never erases configurations, changes the default or reroutes an
    /// existing conversation. Its bound ref is checked again before dispatch.
    @discardableResult
    func chooseActiveRemoteAgents(_ refs: Set<RemoteAgentRef>) -> Bool {
        let saved = remoteAgentInventory().allowanceRefs
        guard refs.count <= Constants.maxConfiguredGateways, refs.isSubset(of: saved) else { return false }
        persistGatewayFreeSelection(GatewayFreeSelection(selectedRefs: Set(refs.map(\.rawString)),
            reviewedRefs: Set(saved.map(\.rawString))))
        return true
    }

    private func persistGatewayFreeSelection(_ selection: GatewayFreeSelection) {
        guard let data = try? JSONEncoder().encode(selection) else { return }
        defaults.set(data, forKey: GatewayFreeSelection.storageKey)
        iCloudStore.set(data, forKey: GatewayFreeSelection.storageKey)
        postSettingsDidChangeRemotely()
    }

    enum GatewayConfigurationCommitResult: Sendable, Equatable {
        case committed(urlChanged: Bool)
        case limitReached
        case invalidConfiguration
        case missingToken
        case credentialWriteFailed
    }

    /// The manual editor and pairing importer commit through this single actor
    /// turn. Capacity is checked before any write, including the Keychain; no
    /// suspension can let another window claim the last slot between that check
    /// and persistence. A credential write is the only fallible mutation and
    /// happens first, so its failure leaves the previous definition intact.
    /// Low-level setters remain uncapped for migration, sync and restoration.
    func commitRemoteAgentConfiguration(
        ref: RemoteAgentRef,
        url: URL,
        authScheme: RemoteAgentAuthScheme,
        token: String?,
        fingerprint: String?,
        model: String?,
        customGateway: CustomGateway?
    ) -> GatewayConfigurationCommitResult {
        guard canConfigureRemoteAgent(ref) else { return .limitReached }
        let activationBefore = gatewayActivationState()
        let isNew = ref != .builtin(.openrouter) && !activationBefore.savedRefs.contains(ref)
        guard EndpointURLPolicy.isAdmissible(url),
              !(fingerprint != nil && EndpointURLPolicy.pinCannotApply(to: url)) else {
            return .invalidConfiguration
        }
        var roster = persistedCustomGateways()
        if case .custom(let id) = ref {
            guard let customGateway, customGateway.id == id else { return .invalidConfiguration }
            if let index = roster.firstIndex(where: { $0.id == id }) {
                roster[index] = customGateway
            } else {
                roster.append(customGateway)
            }
        }
        let effectiveToken = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        if authScheme.requiresToken {
            // nil means keep the saved credential. A supplied replacement
            // that trims to empty must never turn into permission to reuse it.
            if let effectiveToken {
                guard !effectiveToken.isEmpty else { return .missingToken }
                do { try setRemoteAgentToken(effectiveToken, for: ref) }
                catch { return .credentialWriteFailed }
            } else if getRemoteAgentToken(for: ref)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                return .missingToken
            }
        }
        let urlChanged = getRemoteAgentURL(for: ref) != url
        if case .custom = ref {
            persistCustomGateways(roster)
            pruneRetiredBadges(liveIDs: Set(roster.map(\.id)))
        }
        setRemoteAgentURL(url, for: ref)
        setRemoteAgentAuthScheme(authScheme, for: ref)
        if authScheme == .none { try? clearRemoteAgentToken(for: ref) }
        setRemoteAgentCertFingerprint(fingerprint, for: ref)
        if case .builtin(let backend) = ref,
           RemoteAgentBackendRegistry.lookup(id: backend).showsModelField {
            setRemoteAgentModel(model, for: ref)
        }
        let access = proAccess()
        if isNew, !access.hasProAccess {
            let saved = activationBefore.savedRefs.union([ref])
            persistGatewayFreeSelection(GatewayFreeSelection(
                selectedRefs: Set(activationBefore.activeRefs.union([ref]).map(\.rawString)),
                reviewedRefs: Set(saved.map(\.rawString))))
        }
        return .committed(urlChanged: urlChanged)
    }

    /// Change decoration only if the row still exists. A check in the view model
    /// followed by a separate upsert could resurrect a gateway forgotten between
    /// those actor hops, or overwrite a concurrently edited name/model.
    @discardableResult
    func updateExistingCustomGatewayBadge(id: UUID, colorID: String?, monogram: String?) -> Bool {
        var list = persistedCustomGateways()
        guard let index = list.firstIndex(where: { $0.id == id }) else { return false }
        list[index].colorID = colorID
        list[index].monogram = monogram
        persistCustomGateways(list)
        return true
    }

    /// Add or update a custom gateway's ROSTER fields (name / model / badge).
    /// URL / token / cert are persisted separately via the per-ref setters at
    /// the call site. ADD is capped at `Constants.maxCustomGateways` — returns
    /// `false` (UI surfaces the cap hint) when full; UPDATE never trips the cap.
    @discardableResult
    func upsertCustomGateway(_ gateway: CustomGateway) -> Bool {
        var list = persistedCustomGateways()
        if let index = list.firstIndex(where: { $0.id == gateway.id }) {
            list[index] = gateway
        } else {
            guard list.count < Constants.maxCustomGateways else { return false }
            list.append(gateway)
        }
        persistCustomGateways(list)
        // A gateway that exists cannot also be a forgotten one. Covers both a
        // recreation under a recycled uuid and a record derived from a roster
        // snapshot that was merely stale.
        pruneRetiredBadges(liveIDs: Set(list.map(\.id)))
        return true
    }

    /// Delete a custom gateway: clears its per-ref URL / token / cert slots AND
    /// its roster entry. Conversations bound to it then resolve nil →
    /// `remoteAgentNotConfigured` (NO reroute). If it was the default pointer,
    /// `repointDefaultAfterForget(of:)` decides where the default lands: a SINGLE
    /// surviving send-able gateway is adopted and announced; two or more park on
    /// a built-in so the user chooses rather than inherits.
    func deleteCustomGateway(id: UUID) {
        let ref = RemoteAgentRef.custom(id)
        // CAPTURE THE POINTER FIRST, and read it RAW. Every clear below strips
        // this ref's stored evidence, and the RESOLVER drops a pointer whose
        // custom ref has no evidence left — so asking it AFTER the purge always
        // returns some other gateway, the `== ref` test below never fires, and
        // the re-point (plus its `clearActiveConversation()`) is dead code.
        // Asking the resolver at all is also what lets the pointer move under
        // this delete's feet: it can adopt a survivor as a side effect of merely
        // being read. The raw stored string is the question this line is asking.
        let wasDefault = storedDefaultRef() == ref
        setRemoteAgentURL(nil, for: ref)
        try? clearRemoteAgentToken(for: ref)
        setRemoteAgentCertFingerprint(nil, for: ref)
        clearRemoteAgentAuthScheme(for: ref)
        setRemoteAgentModel(nil, for: ref)
        clearAuxiliaryRemoteAgentSlots(for: ref)

        // Drop a Watch override that pointed at the deleted gateway so the next
        // broadcast couriers a valid Watch-effective default. `watchDefaultOverrideRef()`
        // would already withhold it lazily, but that reader retains the string on
        // purpose; a Forget is the statement of intent that earns the removal, and
        // clearing it HERE lets the `persistCustomGateways` post below re-broadcast
        // the corrected value. Demotes the wrist to "Follow iPhone".
        if defaults.string(forKey: Constants.remoteAgentWatchDefaultBackendKey) == ref.rawString {
            defaults.removeObject(forKey: Constants.remoteAgentWatchDefaultBackendKey)
        }

        var list = persistedCustomGateways()
        list.removeAll { $0.id == id }
        persistCustomGateways(list)

        // Collect this gateway's whole per-uuid key family — the file-server
        // slots in particular, which no setter above owns. Runs AFTER the roster
        // write so `clearFileTransferConfig`'s invalidate-first `available=false`
        // has already reached KVS; the peers see the revocation, then the key
        // removal, and land on the same verdict either way.
        //
        // This is the ONLY collector for a gateway's key family, which is why it
        // must be complete: a family missed here leaks forever, and nothing
        // sweeps for orphans (see the note above `gatewayOwnedKeyPrefixes` for
        // why a roster-driven sweep is unsafe).
        purgeGatewayOwnedSlots(for: id)

        if wasDefault {
            repointDefaultAfterForget(of: ref)
        }

        // Flag everything this delete removed for upload. `synchronize()` is
        // an advisory nudge, not a fence — it promises no ordering or
        // immediacy — but it runs here at the operation boundary, AFTER the
        // roster shrink and the per-uuid purge, so the whole delete is dirty
        // by the time the system schedules the push.
        iCloudStore.synchronize()
    }

    /// Remove the per-ref slots that no dedicated setter owns — the gateway's
    /// image-history policy, its transport hint, and this device's last-success
    /// record and streaming choice. Called from BOTH Forget paths.
    ///
    /// They are removed, not defaulted: a written-back default value is
    /// indistinguishable from a user choice on the next read, and the orphan
    /// sweep can only recognise a slot as dead if the key is gone. The policy
    /// key is dual-written, so its removal must reach BOTH stores or the next
    /// inbound mirror re-hydrates it — the shape `deleteCustomVoiceEndpoint(id:)`
    /// already uses. The other three are App-Group-only by design (see their
    /// `Constants` docs), so removing them from KVS would be meaningless.
    func clearAuxiliaryRemoteAgentSlots(for ref: RemoteAgentRef) {
        // Forget is explicit. Never re-arm the coordinator just because a
        // replacement key arrives later, even if a Keychain deletion failed.
        if case .builtin(.openrouter) = ref, coordinatorConfiguration().provider != .custom {
            setCoordinatorEnabled(false)
        }
        let policyKey = Constants.imageHistoryPolicyKey(for: ref)
        defaults.removeObject(forKey: policyKey)
        iCloudStore.removeObject(forKey: policyKey)

        defaults.removeObject(forKey: Constants.remoteAgentTransportHintKey(for: ref))
        defaults.removeObject(forKey: Constants.remoteAgentLastChatSuccessKey(for: ref))
        defaults.removeObject(forKey: Self.streamOverridePrefix + ref.storageKeySuffix)
        clearCoordinatorProfile(for: ref)

        // The retired single-config slot. A built-in Forget that leaves it
        // behind lets `migrateRemoteAgentToPerBackend` (or the legacy read
        // fallback) re-seed the gateway the user just removed.
        if case .builtin(let backend) = ref,
           defaults.string(forKey: Constants.remoteAgentBackendKey) == backend.rawValue {
            defaults.removeObject(forKey: Constants.remoteAgentURLKey)
            iCloudStore.removeObject(forKey: Constants.remoteAgentURLKey)
            defaults.removeObject(forKey: Constants.remoteAgentBackendKey)
            iCloudStore.removeObject(forKey: Constants.remoteAgentBackendKey)
            defaults.removeObject(forKey: Constants.remoteAgentCertFingerprintKey)
        }
    }

    // MARK: - Custom Gateways — Retired badges (App-Group JSON, never KVS)

    /// The forgotten-gateway badges this device knows about, newest first.
    func retiredGatewayBadges() -> [RetiredGatewayBadge] {
        guard let data = defaults.data(forKey: Constants.retiredGatewayBadgesKey),
              let list = try? JSONDecoder().decode([RetiredGatewayBadge].self, from: data)
        else { return [] }
        return list
    }

    /// Freeze a custom gateway's badge identity before it is deleted.
    ///
    /// MUST be called while the roster entry still exists — the monogram is
    /// often DERIVED from the name, so after `deleteCustomGateway` there is
    /// nothing left to freeze.
    ///
    /// Returns whether a changed record for `id` is retained afterwards.
    /// False covers unchanged records, empty identities and immediate eviction
    /// when `date` predates every record kept by the retention trim.
    @discardableResult
    func retireCustomGatewayBadge(
        id: UUID, at date: Date = Date(), explicitRemoval: Bool = false
    ) -> Bool {
        guard let gateway = persistedCustomGateways().first(where: { $0.id == id }) else {
            return false
        }
        return retireCustomGatewayBadge(gateway, at: date, explicitRemoval: explicitRemoval)
    }

    /// Freeze from an entry the CALLER already holds. The inbound roster paths
    /// (`handleICloudChange` / `reconcileCustomGatewaysFromKVSCache`) overwrite
    /// the local roster BEFORE retiring — the shrunken roster is what reveals
    /// which entries vanished — so a by-id lookup there comes up empty and
    /// would silently freeze nothing. They pass the outgoing snapshot entry
    /// instead; the by-id overload above stays for the Forget site, which runs
    /// while the entry still exists.
    @discardableResult
    func retireCustomGatewayBadge(
        _ gateway: CustomGateway, at date: Date = Date(), explicitRemoval: Bool = false
    ) -> Bool {
        guard let badge = RetiredGatewayBadge.freeze(gateway, at: date, explicitRemoval: explicitRemoval),
              let updated = retiredGatewayBadges().retiring(badge)
        else { return false }
        persistRetiredGatewayBadges(updated)
        return updated.contains { $0.id == gateway.id }
    }

    /// App Group ONLY — never iCloud KVS (`RetiredGatewayBadge` carries the
    /// rationale).
    ///
    /// Deliberately does NOT post `.settingsDidChangeRemotely` itself. That
    /// notification wakes `PhoneSessionManager` into a full token-bearing
    /// broadcast — which retiring N gateways during one iCloud change would fire
    /// N times. The callers that DO change visible state (`deleteCustomGateway`
    /// and the two inbound roster paths) already post for their own reasons.
    private func persistRetiredGatewayBadges(_ list: [RetiredGatewayBadge]) {
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Constants.retiredGatewayBadgesKey)
        }
    }

    /// Reconcile the retirement records against a roster change: retire every
    /// custom that VANISHED between the two snapshots, and drop any record whose
    /// gateway is present again.
    ///
    /// This is how a peer device learns about a Forget performed elsewhere. The
    /// roster itself syncs, the records do not, so each device recomputes the
    /// same conclusion from the disappearance it already observes. Called from
    /// both inbound roster paths (cold-launch hydration and the KVS change
    /// mirror) BEFORE the local copy is overwritten, because the outgoing entry
    /// is the only place the monogram and colour still exist.
    ///
    /// The prune is what keeps a wrong guess cheap: an initial-sync change can
    /// deliver a server roster older than a gateway this device just created,
    /// which looks exactly like a Forget. That record is already invisible
    /// (`gatewayBadgeRoster()` prefers the live entry) and is now dropped
    /// outright the next time the roster names the gateway again.
    ///
    /// Deliberately not gated on "some conversation still references it": that
    /// check would couple settings sync to the conversation store, and the cost
    /// of being wrong is one unused record occupying a cap slot — invisible,
    /// since a badge only ever renders for a conversation that names it.
    func retireVanishedCustomGateways(previous: [CustomGateway], current: [CustomGateway]) {
        let surviving = Set(current.map(\.id))
        for gone in previous where !surviving.contains(gone.id) {
            // Freeze from the SNAPSHOT entry, not by id: both callers have
            // already overwritten the persisted roster, so `gone` is the last
            // copy of the monogram and colour anywhere on this device.
            retireCustomGatewayBadge(gone)
        }
        pruneRetiredBadges(liveIDs: surviving)
    }

    /// Drop retirement records for gateways that are live again. Runs wherever
    /// the live roster is written, so a record derived from a stale roster
    /// self-corrects instead of holding a retention slot forever.
    private func pruneRetiredBadges(liveIDs: Set<UUID>) {
        let list = retiredGatewayBadges()
        let pruned = list.pruning(liveIDs: liveIDs)
        guard pruned.count != list.count else { return }
        persistRetiredGatewayBadges(pruned)
    }

    /// Badge identity for EVERY gateway a conversation list may need to draw —
    /// the live roster plus the forgotten ones, adapted into the same shape the
    /// badge resolvers already take.
    ///
    /// Display surfaces only. Routing, the picker, the cap check, configured-ref
    /// discovery and the share-target snapshot keep reading `customGateways()`:
    /// a forgotten gateway must never be selectable, and keeping the two rosters
    /// as separate calls means a consumer that does not know about retirement
    /// cannot accidentally receive one.
    func gatewayBadgeRoster() -> [CustomGateway] {
        customGateways().unioningRetired(retiredGatewayBadges())
    }

    /// One actor-consistent display snapshot for Usage. Historical identities
    /// stay separate from the roster used for routing and gateway allowances.
    func usageGatewayIdentitySnapshot() -> UsageGatewayIdentitySnapshot {
        UsageGatewayIdentitySnapshot(live: customGateways(), retired: retiredGatewayBadges())
    }

    private func persistCustomGateways(_ list: [CustomGateway]) {
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Constants.customGatewaysRegistryKey)
            iCloudStore.set(data, forKey: Constants.customGatewaysRegistryKey)
            iCloudStore.synchronize()
        }
        postSettingsDidChangeRemotely()
    }

    /// ONE classification pass over every gateway this device knows about — the
    /// built-ins plus the custom roster — inside a single actor turn.
    ///
    /// This is the canonical gateway-state query; `configuredRemoteAgentRefs()`,
    /// `partiallyConfiguredRemoteAgentRefs()` and `removableRemoteAgentRefs()`
    /// are projections of it. They used to be independent passes, which meant a
    /// caller reading two of them took two actor hops with unrelated awaits in
    /// between — an iCloud change landing in the gap could show the SAME ref as
    /// both configured and incomplete, or as neither. Deriving every answer from
    /// one set of slot reads makes that unrepresentable rather than unlikely.
    ///
    /// The roster travels WITH the entries for the same reason: resolving a
    /// display name or a canonical `custom-gateway#N` ordinal from a separately
    /// fetched roster can describe a different moment than the classification.
    func remoteAgentInventory() -> RemoteAgentInventory {
        // Migrations FIRST: they can seed per-ref slots from the retired
        // single-config keys, and classifying against pre-migration storage would
        // report a gateway as untouched for exactly one pass.
        ensureKeychainMigrated()
        ensureRemoteAgentMigrated()
        let roster = customGateways()
        #if DEBUG
        // QA overrides are complete by construction — nothing on a QA rig is
        // half-configured, and the override's own slots are synthetic.
        if QAMode.isActive, !QAMode.gatewayOverrides.isEmpty || QAMode.customGatewayOverride != nil {
            var entries = RemoteAgentBackend.allCases.map { backend -> RemoteAgentInventoryEntry in
                let ref = RemoteAgentRef.builtin(backend)
                let overridden = QAMode.gatewayOverrides[backend] != nil
                return RemoteAgentInventoryEntry(
                    ref: ref,
                    readiness: overridden ? .configured : .untouched,
                    // Removability stays HONEST even under a QA override: it is a
                    // storage fact, not a readiness verdict. Hardcoding it false
                    // for non-overridden refs hid the editor's Forget section on a
                    // gateway that really did hold state, during the exact runs
                    // used to screenshot that editor.
                    hasRemovableState: overridden || hasRemovableRemoteAgentSlots(ref)
                )
            }
            if let override = QAMode.customGatewayOverride {
                // built-ins first, custom last (production order)
                entries.append(RemoteAgentInventoryEntry(
                    ref: .custom(override.gateway.id),
                    readiness: .configured,
                    hasRemovableState: true
                ))
            }
            return RemoteAgentInventory(customGateways: roster, entries: entries)
        }
        #endif
        var entries = RemoteAgentBackend.allCases.map { classifyRemoteAgent(.builtin($0)) }
        // Only ROSTER customs are enumerated: a per-uuid slot whose roster entry
        // is gone has no name, no editor and no way to be repaired, so surfacing
        // it as a gateway would be a dead end. `scripts/cleanup-orphan-slots.sh`
        // owns that litter.
        entries.append(contentsOf: roster.map { classifyRemoteAgent(.custom($0.id), rosterMember: true) })
        return RemoteAgentInventory(customGateways: roster, entries: entries)
    }

    /// Classify ONE gateway. Every slot is read exactly once at the top and all
    /// three answers are derived from those same values — the property that
    /// makes readiness and removability describe one moment.
    private func classifyRemoteAgent(
        _ ref: RemoteAgentRef,
        rosterMember: Bool = false
    ) -> RemoteAgentInventoryEntry {
        // Send-ability comes from the SHARED predicate, so the cheap
        // `configuredRemoteAgentRefs()` path and this pass can never disagree
        // about what "configured" means.
        let configured = isRemoteAgentSendable(ref)

        // --- Evidence of a setup attempt --------------------------------------
        // Everything here is a defaults/KVS read. The RAW url/scheme slots are
        // deliberately unfiltered: `getRemoteAgentURL` drops a value
        // `EndpointURLPolicy` rejects, so a malformed URL the user really did save
        // reads as "never touched" through the resolved getter — and Diagnostics
        // then stays silent about a gateway that cannot work.
        //
        // For a fixed-endpoint built-in (OpenRouter) the app SYNTHESIZES the URL,
        // so URL presence proves nothing — which is why the raw slot, not the
        // resolved one, is what counts. Without that, every fresh install would
        // read "OpenRouter setup incomplete" forever.
        let cheapEvidence = rosterMember
            || rawStoredString(Constants.remoteAgentURLKey(for: ref)) != nil
            || rawStoredString(Constants.remoteAgentAuthSchemeKey(for: ref)) != nil
            || (getRemoteAgentModel(for: ref)?.isEmpty == false)
            || getRemoteAgentCertFingerprint(for: ref) != nil

        // A token with NO other slot is real evidence — the cross-device case
        // where the iCloud Keychain landed before KVS. But it is the ONLY reason
        // to pay for a Keychain query here, so it is asked last and only when
        // nothing cheaper already settled the answer.
        let hasToken = cheapEvidence ? false : (getRemoteAgentToken(for: ref)?.isEmpty == false)
        let evidence = cheapEvidence || hasToken

        let readiness: RemoteAgentReadiness = configured
            ? .configured
            : (evidence ? .incomplete : .untouched)

        return RemoteAgentInventoryEntry(
            ref: ref,
            readiness: readiness,
            // `cheapEvidence` implies a probed prefix is present (roster
            // membership short-circuits; every other disjunct IS one of the
            // probed keys), so the token never has to be re-read to answer this.
            hasRemovableState: rosterMember
                || hasToken
                || cheapEvidence
                || hasRemovableRemoteAgentSlots(ref)
        )
    }

    /// The ONE send-ability predicate (keyless-aware, FAILS CLOSED).
    ///
    /// A URL is always required. `.none` (keyless) is send-able on URL alone;
    /// `.bearer` also needs a non-empty token — and a Keychain read that failed
    /// (locked device, unsigned build) returns nil, which reads as
    /// not-configured rather than as a silent keyless downgrade.
    ///
    /// A descriptor-REQUIRED model (OpenRouter) is required too: cross-device the
    /// model (KVS) and the token (Keychain) sync on SEPARATE channels, so the
    /// token can land first and momentarily make a model-less OpenRouter look
    /// send-able when a send would fail.
    ///
    /// Reads are ordered cheapest-first and SHORT-CIRCUIT, so an untouched
    /// gateway costs zero Keychain queries. That matters: this runs for every ref
    /// on `configuredRemoteAgentRefs()`, which is consulted from warm paths
    /// (window appear, conversation open, menu-bar arm, CarPlay, share-target
    /// snapshot) — an unconditional per-ref `SecItem` query there would put
    /// several serialized Keychain round-trips on each of them.
    private func isRemoteAgentSendable(_ ref: RemoteAgentRef) -> Bool {
        guard getRemoteAgentURL(for: ref) != nil else { return false }
        if case .builtin(let backend) = ref,
           RemoteAgentBackendRegistry.lookup(id: backend).requiresModel,
           (getRemoteAgentModel(for: ref) ?? "").isEmpty {
            return false
        }
        if getRemoteAgentAuthScheme(for: ref) == .none { return true }
        guard let token = getRemoteAgentToken(for: ref), !token.isEmpty else { return false }
        return true
    }

    /// Whether any probed per-ref SLOT survives for `ref` — the defaults/KVS half
    /// of "would Forget erase anything", deliberately WIDER than setup evidence
    /// (see `RemoteAgentInventory.swift`'s header for why the two differ).
    /// Callers add roster membership and the Keychain token themselves.
    private func hasRemovableRemoteAgentSlots(_ ref: RemoteAgentRef) -> Bool {
        let suffix = ref.storageKeySuffix
        for key in Self.gatewayUserStateKeyPrefixes.map({ $0 + suffix }) {
            if defaults.object(forKey: key) != nil { return true }
            if iCloudAvailable, iCloudStore.object(forKey: key) != nil { return true }
        }
        return false
    }

    /// A stored string from either store, WITHOUT the admissibility filtering
    /// the typed getters apply — "is there a value here" rather than "is the
    /// value usable". App Groups first, iCloud KVS second, matching every other
    /// durable read's order.
    private func rawStoredString(_ key: String) -> String? {
        if let local = defaults.string(forKey: key), !local.isEmpty { return local }
        guard iCloudAvailable, let remote = iCloudStore.string(forKey: key), !remote.isEmpty else {
            return nil
        }
        return remote
    }

    /// Every gateway that can SEND right now, built-ins (in
    /// `RemoteAgentBackend.allCases` order) first, then customs in roster order.
    /// An ordered array rather than a set because the picker renders in a stable
    /// order. `isRemoteAgentSendable` is the predicate — a resolvable URL, plus a
    /// required model, plus a readable token unless the ref is explicitly keyless.
    ///
    /// This is a warm path (window appear, conversation open, menu-bar arm,
    /// CarPlay and share-target snapshots). Send readiness short-circuits before
    /// the Keychain for an untouched gateway. Free access additionally needs one
    /// inventory pass so temporarily unreadable saved definitions still occupy
    /// their slot; verified Pro skips that pass. Never perform it per candidate.
    func configuredRemoteAgentRefs() -> [RemoteAgentRef] {
        #if DEBUG
        if QAMode.isActive, !QAMode.gatewayOverrides.isEmpty || QAMode.customGatewayOverride != nil {
            var qaRefs = RemoteAgentBackend.allCases
                .filter { QAMode.gatewayOverrides[$0] != nil }
                .map(RemoteAgentRef.builtin)
            if let override = QAMode.customGatewayOverride {
                qaRefs.append(.custom(override.gateway.id))   // built-ins first, custom last
            }
            return qaRefs
        }
        #endif
        ensureKeychainMigrated()
        ensureRemoteAgentMigrated()
        // One plan snapshot for the entire projection. Re-resolving it for each
        // ref would scan every saved definition and its Keychain token N times
        // after a Pro user returns to the free plan with a large retained roster.
        let activation = proAccess().hasProAccess ? nil : gatewayActivationState()
        var refs = RemoteAgentBackend.allCases
            .map(RemoteAgentRef.builtin)
            .filter { isRemoteAgentSendable($0) && (activation?.permits($0) ?? true) }
        for gateway in customGateways() where isRemoteAgentSendable(.custom(gateway.id)) && (activation?.permits(.custom(gateway.id)) ?? true) {
            refs.append(.custom(gateway.id))
        }
        return refs
    }

    /// Gateways that are PARTIALLY configured on this device — user-stored
    /// evidence exists but the ref is NOT send-able (`isRemoteAgentConfigured`
    /// false): a `.bearer` ref whose token didn't sync/resolve here (URL rides
    /// iCloud KVS, token rides iCloud Keychain — separate channels), or an
    /// OpenRouter ref whose token and required model landed unevenly.
    /// `configuredRemoteAgentRefs()` drops these fail-closed, so a healthy
    /// sibling gateway would otherwise mask them entirely — Diagnostics
    /// surfaces the anonymous COUNT (kind/ordinal only, never a name/URL).
    /// Evidence is USER-STORED state only: for a fixed-endpoint (hosted-model)
    /// built-in, `getRemoteAgentURL` returns the app-fixed descriptor URL
    /// unconditionally, so URL presence proves nothing — a stored token or
    /// model is the evidence there; else every fresh install would read
    /// "OpenRouter partial" forever. Same ordering as the configured query.
    func partiallyConfiguredRemoteAgentRefs() -> [RemoteAgentRef] {
        remoteAgentInventory().incompleteRefs
    }

    /// Every ref holding something Forget would erase — what the editor's
    /// destructive section keys on.
    ///
    /// Deliberately NOT the same question as "is this gateway's setup
    /// incomplete": auxiliary residue (a transport hint, an image-history
    /// policy) is worth offering to remove without implying the gateway is
    /// broken. The one-way implication that MUST hold — incomplete ⇒ removable,
    /// so the row that says "go remove it" always finds a Forget button waiting
    /// — is locked by `RemoteAgentInventoryTests`.
    func removableRemoteAgentRefs() -> Set<RemoteAgentRef> {
        remoteAgentInventory().removableRefs
    }

    /// Whether this device holds evidence that setup was ever ATTEMPTED for a
    /// gateway — i.e. its readiness is anything but `.untouched`. Used by the
    /// default-pointer self-heal to tell a real (if broken) gateway from a slot
    /// that was never filled in.
    ///
    /// Classifies the ONE ref rather than projecting the whole inventory: the
    /// self-heal runs on `defaultRemoteAgentRef()`, which every send consults,
    /// and a full pass would turn one Keychain read into one per gateway.
    ///
    /// Evidence remains App-Group-backed. The token contributes only as one
    /// disjunct, so a locked Keychain can never make evidence read ABSENT for a
    /// gateway whose URL/model/scheme slot exists — the property the self-heal
    /// depends on to avoid deleting a default pointer during a transient
    /// pre-first-unlock failure.
    func hasStoredRemoteAgentEvidence(_ ref: RemoteAgentRef) -> Bool {
        ensureKeychainMigrated()
        ensureRemoteAgentMigrated()
        let rosterMember: Bool = {
            if case .custom(let id) = ref { return customGateways().contains { $0.id == id } }
            return false
        }()
        return classifyRemoteAgent(ref, rosterMember: rosterMember).readiness != .untouched
    }

    /// Whether the SYNC-OWNED half of a gateway's definition is present — the
    /// only part a peer device's Forget can take away from here.
    ///
    /// Narrower than `hasStoredRemoteAgentEvidence` on purpose, and the two are
    /// not interchangeable. Evidence deliberately counts a locally pinned
    /// certificate, which NEVER syncs: use it to detect a peer's deletion and a
    /// user who once pinned a cert for that gateway is stuck with evidence that
    /// can never go away, so the deletion is never detected and the pointer sits
    /// dangling forever. The URL / auth-scheme / model slots are exactly the ones
    /// the inbound mirror in `handleICloudChange` clears, so a
    /// present-before/absent-after test over them means "the peer removed it"
    /// and nothing else.
    ///
    /// Not the send-ability predicate either: that one fails CLOSED on an
    /// unreadable Keychain, which before first unlock reads every gateway as gone
    /// and would turn a locked device into a mass deletion signal.
    private func hasSyncedRemoteAgentDefinition(_ ref: RemoteAgentRef) -> Bool {
        rawStoredString(Constants.remoteAgentURLKey(for: ref)) != nil
            || rawStoredString(Constants.remoteAgentAuthSchemeKey(for: ref)) != nil
            || (getRemoteAgentModel(for: ref)?.isEmpty == false)
    }

    /// The stored DEFAULT pointer when it names a BUILT-IN that is defined here —
    /// the shape the peer-Forget check in `handleICloudChange` has to capture
    /// BEFORE the mirrors run.
    ///
    /// Reads the raw stored string rather than calling `defaultRemoteAgentRef()`:
    /// that reader resolves, and resolving WRITES (an adoption, or the silent
    /// single-gateway bootstrap) and runs the device-local migration — neither of
    /// which belongs in a detection step that fires on every unrelated language
    /// or voice push. Built-ins only — a dangling CUSTOM pointer is already
    /// dropped by the resolver itself; the built-in exemption there is precisely
    /// what leaves this case unhandled.
    private func storedDefaultBuiltInIfDefined() -> RemoteAgentRef? {
        guard let raw = defaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey),
              let ref = RemoteAgentRef(rawString: raw),
              ref.isBuiltin,
              hasSyncedRemoteAgentDefinition(ref) else {
            return nil
        }
        return ref
    }

    /// Built-in-only view of configured refs (forwards). Kept for callers not
    /// yet ported to refs; delete once every consumer uses `configuredRemoteAgentRefs()`.
    func configuredRemoteAgentBackends() -> [RemoteAgentBackend] {
        configuredRemoteAgentRefs().compactMap {
            if case .builtin(let backend) = $0 { return backend }
            return nil
        }
    }

    // MARK: - Remote Agent — Per-Backend Atomic Snapshot (multi-gateway)

    /// Atomic snapshot of a SPECIFIC backend's configured gateway. Single actor
    /// hop (mirrors the zero-arg `remoteAgentSnapshot()` + `activeSTTSnapshot()`).
    /// Returns nil when the per-backend URL is missing — URL is the hard-required
    /// field; token / fingerprint are independently optional (matching the
    /// single-slot snapshot's "backend OR url missing → nil" semantics, here
    /// the backend is supplied so only url gates).
    ///
    /// `activeSessionID` is read from the GLOBAL session slot — the
    /// active-conversation/session pointer is NOT per-backend; the bound backend
    /// is recovered from the resolved `Conversation.backend`.
    func remoteAgentSnapshot(for ref: RemoteAgentRef) -> RemoteAgentSnapshot? {
        guard isRemoteAgentActive(ref) else { return nil }
        return remoteAgentConfigurationSnapshot(for: ref)
    }

    /// Administrative configuration access, including inactive saved gateways.
    /// Sending always uses the access-checked snapshot above.
    func remoteAgentConfigurationSnapshot(for ref: RemoteAgentRef) -> RemoteAgentSnapshot? {
        #if DEBUG
        if QAMode.isActive, case .builtin(let backend) = ref, let override = QAMode.gatewayOverrides[backend] {
            return RemoteAgentSnapshot(
                backend: backend,
                ref: ref,
                url: override.url,
                token: override.token,
                authScheme: .bearer,
                model: nil,
                certFingerprintHex: nil,
                activeSessionID: nil
            )
        }
        if QAMode.isActive, case .custom(let id) = ref,
           let override = QAMode.customGatewayOverride, override.gateway.id == id {
            return RemoteAgentSnapshot(
                backend: .openclaw,            // status-map carrier (.unified for all)
                ref: ref,
                url: override.url,
                token: override.token,
                authScheme: .bearer,
                model: override.gateway.model, // exercises the model-on-wire path
                certFingerprintHex: nil,
                activeSessionID: nil
            )
        }
        #endif
        ensureKeychainMigrated()
        ensureRemoteAgentMigrated()

        // Resolve the status-map carrier + optional model by ref kind. A custom
        // with no roster entry (deleted) is NOT configured → nil.
        let statusBackend: RemoteAgentBackend
        let model: String?
        switch ref {
        case .builtin(let backend):
            statusBackend = backend
            // Hosted-model built-ins (OpenRouter, `showsModelField`) carry their
            // persisted model on the wire; self-hosted built-ins (OpenClaw /
            // Hermes, `model == .unsupported`) pick it server-side → nil.
            let descriptor = RemoteAgentBackendRegistry.lookup(id: backend)
            model = descriptor.showsModelField ? getRemoteAgentModel(for: ref) : nil
        case .custom(let id):
            guard let gateway = customGateway(id: id) else { return nil }
            statusBackend = .openclaw   // status-map carrier (.unified for all)
            model = gateway.model
        }

        guard let url = getRemoteAgentURL(for: ref) else {
            return nil
        }
        let certFingerprint = getRemoteAgentCertFingerprint(for: ref)
        // READ FENCE, the backstop for a pair this build cannot create. A saved
        // fingerprint on a plain-`http` address can never be compared — no TLS
        // handshake happens, so no challenge reaches `RemoteAgentTrustEvaluator`
        // — and the editor and the pairing parser both refuse the combination.
        // A version-skewed peer syncing one in through KVS is the remaining
        // route, and it takes the same treatment an inadmissible URL already
        // gets, for the identical stated reason: whatever put the value there, an
        // inadmissible configuration never resolves into something the app will
        // request. Nil routes to the existing not-configured path.
        if certFingerprint != nil, EndpointURLPolicy.pinCannotApply(to: url) {
            return nil
        }
        return RemoteAgentSnapshot(
            backend: statusBackend,
            ref: ref,
            url: url,
            token: getRemoteAgentToken(for: ref),
            authScheme: getRemoteAgentAuthScheme(for: ref),
            model: model,
            certFingerprintHex: certFingerprint,
            activeSessionID: getRemoteAgentActiveSession()
        )
    }

    /// Built-in convenience overload — forwards to the ref-based canonical.
    func remoteAgentSnapshot(for backend: RemoteAgentBackend) -> RemoteAgentSnapshot? {
        remoteAgentSnapshot(for: .builtin(backend))
    }

    /// Resolve a snapshot for a conversation's bound backend (the persisted
    /// `Conversation.backend` raw string). Maps rawValue → enum → per-backend
    /// snapshot; returns nil on an UNKNOWN raw value OR an unconfigured backend
    /// — the routing caller maps nil to `.remoteAgentNotConfigured`
    /// (no silent reroute to default). The routing layer consumes this.
    func remoteAgentSnapshot(forConversationBackend rawValue: String) -> RemoteAgentSnapshot? {
        guard let ref = RemoteAgentRef(rawString: rawValue) else {
            return nil
        }
        // Deleted custom: the roster entry is gone (and the per-ref URL slot
        // cleared by `deleteCustomGateway`) → nil → caller maps to
        // `remoteAgentNotConfigured` (NO silent reroute). The explicit guard
        // also covers a half-deleted state (roster gone, slot lingering).
        if case .custom(let id) = ref, customGateway(id: id) == nil {
            return nil
        }
        return remoteAgentSnapshot(for: ref)
    }

    /// Read the session-continuation policy (the "New conversation" setting).
    /// Falls back to `SessionContinuationPolicy.default` (`.minutes30`) when no
    /// value is stored or the stored raw value is unknown (forward-compat).
    /// Reads App Groups for synchronous, cheap access — this device's OWN
    /// per-device value (no KVS read; never globalized from another device).
    func getSessionContinuationPolicy() -> SessionContinuationPolicy {
        guard let raw = defaults.string(forKey: Constants.sessionContinuationPolicyKey),
              let value = SessionContinuationPolicy(rawValue: raw) else {
            return SessionContinuationPolicy.default
        }
        return value
    }

    /// Persist the session-continuation policy. Writes App Groups locally —
    /// the policy is **genuinely PER-DEVICE**: each device (iPhone / iPad / Mac)
    /// reads its OWN App-Group value (`handleICloudChange` never mirrored this
    /// key inbound, so iPhone and iPad were already independent). No iCloud-KVS
    /// write: the Watch follows the iPhone via the multi-gateway broadcast
    /// envelope's `sessionPolicy` slot (`watchEffectiveSessionContinuationPolicy`),
    /// mirroring how the per-device default gateway is couriered. Posting
    /// `.settingsDidChangeRemotely` triggers `PhoneSessionManager` to re-broadcast
    /// the Watch-effective policy to the wrist.
    func setSessionContinuationPolicy(_ value: SessionContinuationPolicy) {
        defaults.set(value.rawValue, forKey: Constants.sessionContinuationPolicyKey)
        postSettingsDidChangeRemotely()
    }

    /// Read the Watch "read replies aloud" toggle (hosted in iPhone Settings;
    /// the Watch consumes it via `WatchSettingsReader.readRepliesAloud()`).
    /// Default OFF when unset (`object(forKey:) as? Bool ?? false` — never the
    /// bare `bool(forKey:)`). App-Group-local read; hydrated by the setter's
    /// dual-write + the `handleICloudChange` KVS mirror.
    nonisolated func getWatchReadRepliesAloud() -> Bool {
        (defaults.object(forKey: Constants.watchReadRepliesAloudKey) as? Bool) ?? false
    }

    /// Persist the Watch read-aloud toggle. Writes App Groups locally; the
    /// iPhone additionally mirrors to iCloud KVS as the iPhone→Watch courier
    /// (macOS never writes it; iPad edge accepted: last iOS writer steers the
    /// Watch). Unlike `setSessionContinuationPolicy` (now per-device, couriered
    /// via the broadcast envelope), this toggle keeps its KVS dual-write. Posts
    /// `.settingsDidChangeRemotely`.
    func setWatchReadRepliesAloud(_ speak: Bool) {
        defaults.set(speak, forKey: Constants.watchReadRepliesAloudKey)
        #if os(iOS)
        iCloudStore.set(speak, forKey: Constants.watchReadRepliesAloudKey)
        #endif
        postSettingsDidChangeRemotely()
    }

    /// Read the cold-launch landing preference. Falls back to
    /// `OnLaunchMode.default` (`.startNewConversation`) when no value is stored
    /// or the stored raw value is unknown (forward-compat — mirrors
    /// `getSessionContinuationPolicy`).
    func getOnLaunchMode() -> OnLaunchMode {
        guard let raw = defaults.string(forKey: Constants.onLaunchModeKey),
              let value = OnLaunchMode(rawValue: raw) else {
            return OnLaunchMode.default
        }
        return value
    }

    /// Persist the cold-launch landing preference. Dual-writes to App Groups +
    /// iCloud KVS (so the choice rides across the user's devices) and posts
    /// `.settingsDidChangeRemotely` — mirrors `setSessionContinuationPolicy`.
    func setOnLaunchMode(_ value: OnLaunchMode) {
        defaults.set(value.rawValue, forKey: Constants.onLaunchModeKey)
        iCloudStore.set(value.rawValue, forKey: Constants.onLaunchModeKey)
        postSettingsDidChangeRemotely()
    }

    /// Read the currently-active conversation session ID. Nil = no live
    /// session (next turn mints one).
    func getRemoteAgentActiveSession() -> String? {
        let raw = defaults.string(forKey: Constants.remoteAgentActiveSessionKey)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Persist the active session ID. Pass nil to clear (backend
    /// or URL change clears the session so the next turn mints a fresh one).
    func setRemoteAgentActiveSession(_ sessionID: String?) {
        if let sessionID, !sessionID.isEmpty {
            defaults.set(sessionID, forKey: Constants.remoteAgentActiveSessionKey)
        } else {
            defaults.removeObject(forKey: Constants.remoteAgentActiveSessionKey)
        }
        postSettingsDidChangeRemotely()
    }

    // MARK: - Remote Agent — Active-Conversation Pointer
    //
    // PER-DEVICE + IMPLICIT-ONLY. The pointer (`Conversation.id` +
    // `lastActivityAt`) lives in this device's App-Group defaults and is
    // WRITTEN only by HEADLESS quick captures (entry-1 Shortcut / App Intent,
    // Watch, Mac hotkey lane) — the implicit lane the pointer exists for.
    // EXPLICIT surfaces (the in-app thread, notification taps, the Share
    // Extension, CarPlay) never stamp it: a user browsing or sharing must not
    // retarget where the next quick capture lands. Only headless captures
    // READ it to choose a conversation — the in-app thread appends to the
    // visible conversation regardless of the pointer/TTL. The pointer is
    // local-only — **never sent on the wire** and never synced (each
    // device keeps its own quick-capture thread). It is gated by the user's
    // `SessionContinuationPolicy` (default `.minutes30`; `.alwaysNew` → always
    // fresh; `.alwaysContinue` → never expires): a HEADLESS capture the policy
    // resolves to "continue" stays on the same thread; otherwise the caller
    // mints a fresh `Conversation`.

    /// Resolve the active conversation for a HEADLESS capture, gated by the
    /// user's `SessionContinuationPolicy`. Returns the stored `Conversation.id`
    /// when the policy says to continue; otherwise nil (the pointer is stale /
    /// absent / always-new, so the caller mints a fresh conversation and records
    /// it via `recordActiveConversation`).
    ///
    /// `now` is injectable for deterministic tests; production passes `Date()`.
    /// Mirrors the atomic-resolver style of `activeSTTSnapshot()` — the ID, the
    /// timestamp, AND the policy are read inside one actor-isolated call so a
    /// concurrent write can't tear the decision.
    func resolveActiveConversationID(now: Date = Date()) -> UUID? {
        guard let raw = defaults.string(forKey: Constants.remoteAgentActiveConversationIDKey),
              let id = UUID(uuidString: raw) else {
            return nil
        }

        let lastActivity = defaults.double(forKey: Constants.remoteAgentActiveConversationActivityKey)
        // `double(forKey:)` returns 0 for a missing key — treat 0 as "no
        // valid stamp" so an ID written without a timestamp is never resolved
        // as fresh.
        guard lastActivity > 0 else {
            return nil
        }

        // Delegate the continue-vs-fresh decision to the policy's shared pure
        // resolver (the single source of truth, also used by the Watch). Reading
        // the id, the timestamp, AND the policy inside this one actor-isolated
        // call keeps the decision tear-free under a concurrent write.
        return getSessionContinuationPolicy()
            .resolvedConversationID(id: id, lastActivity: lastActivity, now: now)
    }

    /// Return the stored active-conversation pointer id WITHOUT applying the
    /// session-continuation policy / TTL — nil only when no valid id is stored.
    ///
    /// For callers that need the RAW pointer, not a quick-capture routing
    /// decision: `SettingsViewModel` (display) and the `ConversationStore`
    /// delete check (a deleted conversation must not remain the quick-capture
    /// target — compare-then-clear). CarPlay no longer reads it (its session
    /// state is an in-memory per-session var, its own lane). Quick captures
    /// resolve through the TTL-gated `resolveActiveConversationID` instead.
    func currentActiveConversationID() -> UUID? {
        guard let raw = defaults.string(forKey: Constants.remoteAgentActiveConversationIDKey),
              let id = UUID(uuidString: raw) else {
            return nil
        }
        return id
    }

    /// Record a successful HEADLESS turn against `conversationID`, stamping the
    /// pointer's `lastActivityAt` to `now` so the next capture inside the TTL
    /// window continues this thread. Call after a turn lands in the store.
    /// Stamp uses `timeIntervalSinceReferenceDate` to match
    /// `resolveActiveConversationID(now:)`.
    func recordActiveConversation(_ conversationID: UUID, now: Date = Date()) {
        defaults.set(conversationID.uuidString, forKey: Constants.remoteAgentActiveConversationIDKey)
        defaults.set(now.timeIntervalSinceReferenceDate, forKey: Constants.remoteAgentActiveConversationActivityKey)
        postSettingsDidChangeRemotely()
    }

    /// A background reply can arrive after another capture chose a new thread
    /// or the user cleared the pointer. Refresh only the matching thread's
    /// activity, checking and writing in the same actor turn.
    func refreshActiveConversationIfCurrent(_ conversationID: UUID, now: Date = Date()) {
        guard currentActiveConversationID() == conversationID else { return }
        defaults.set(now.timeIntervalSinceReferenceDate, forKey: Constants.remoteAgentActiveConversationActivityKey)
        postSettingsDidChangeRemotely()
    }

    /// Clear the active-conversation pointer (backend / URL change, a
    /// default-gateway re-point, or an explicit "new conversation" action). Next
    /// headless capture mints a fresh `Conversation`.
    func clearActiveConversation() {
        defaults.removeObject(forKey: Constants.remoteAgentActiveConversationIDKey)
        defaults.removeObject(forKey: Constants.remoteAgentActiveConversationActivityKey)
        postSettingsDidChangeRemotely()
    }

    // MARK: - Remote Agent — Atomic Snapshot

    /// Atomic snapshot of the configured Personal AI gateway. Single actor
    /// hop — mirrors `activeSTTSnapshot()` to prevent the same race the
    /// STT snapshot closes (separate `getRemoteAgentURL()` +
    /// `getRemoteAgentToken()` calls could observe a half-cleared config
    /// during a Settings-side edit).
    ///
    /// Returns nil when backend OR URL is missing — those are the two
    /// hard-required fields; a probe / converse with either absent is
    /// `.remoteAgentNotConfigured` territory. Token / fingerprint /
    /// session are independently optional.
    struct RemoteAgentSnapshot: Sendable {
        /// Status-map CARRIER only (`.unified` for every backend, incl.
        /// customs). The TRUE identity is `ref`; `backend` is `.openclaw` for a
        /// custom ref so `snapshot.backend.statusMap` keeps working unchanged.
        let backend: RemoteAgentBackend
        /// The true gateway identity (built-in or custom).
        let ref: RemoteAgentRef
        let url: URL
        let token: String?
        /// Auth scheme — `.bearer` (token required) or `.none` (keyless). An
        /// EXPLICIT field, never inferred from `token == nil`: a transient
        /// Keychain read failure returns a nil token but MUST stay `.bearer`
        /// (fail closed), never silently become keyless. Defaults to `.bearer`.
        let authScheme: RemoteAgentAuthScheme
        /// Optional model — nil for built-ins (omit `model`); a custom's model
        /// when set. Threaded into the `/v1/chat/completions` body.
        let model: String?
        let certFingerprintHex: String?
        let activeSessionID: String?
    }

    /// Zero-arg snapshot — now a FORWARDER to the default backend's per-backend
    /// snapshot (multi-gateway). Kept so every existing (not-yet-rewired) call
    /// site stays green: the global active gateway is the default backend. The
    /// per-backend setters / migration populate the default backend's slots, so
    /// a single-gateway install behaves identically post-migration.
    /// `currentRemoteAgentEnvelope()` rides on this too.
    func remoteAgentSnapshot() -> RemoteAgentSnapshot? {
        remoteAgentSnapshot(for: defaultRemoteAgentRef())
    }

    /// Build the current `RemoteAgentBroadcastEnvelope` for the configured
    /// gateway, stamped with a monotonic
    /// `Date().timeIntervalSinceReferenceDate` timestamp. Returns nil when
    /// the gateway is not configured (backend OR URL missing) —
    /// `PhoneSessionManager` uses that signal to skip the
    /// `transferUserInfo` enqueue for the remote-agent slot (no point
    /// shipping an envelope the Watch can't act on).
    func currentRemoteAgentEnvelope() -> RemoteAgentBroadcastEnvelope? {
        let defaultRef = defaultRemoteAgentRef()
        guard let snapshot = remoteAgentSnapshot(for: defaultRef) else {
            return nil
        }
        // Custom-only display fields (built-ins pass nil for all four). A
        // one-release-old Watch that gates the legacy single envelope through
        // `RemoteAgentBackend(rawValue:)` still routes a built-in default and
        // simply ignores a custom default (graceful degradation).
        let custom: CustomGateway? = defaultRef.customID.flatMap { customGateway(id: $0) }
        // ONE read of the READY lane feeds BOTH wire fields below. Two separate
        // `fileTransferReadySnapshot(for:)` calls could straddle a settings edit
        // and ship a `true` flag beside a different lane's identity — the wrist
        // would then stamp a turn with a lane the request was never built for.
        let fileLane = fileTransferReadySnapshot(for: defaultRef)
        return RemoteAgentBroadcastEnvelope(
            backendRef: defaultRef.rawString,
            url: snapshot.url,
            name: custom?.name,
            // Model comes from the RESOLVED snapshot (not `custom?.model`) so a
            // built-in hosted backend's model (OpenRouter) reaches the Watch.
            // The snapshot's `.custom` arm already mirrors `gateway.model`, so
            // customs are unchanged; self-hosted built-ins resolve nil.
            model: snapshot.model,
            colorID: custom?.colorID,
            monogram: custom?.monogram,
            token: snapshot.token,
            authScheme: snapshot.authScheme,
            certFingerprintHex: snapshot.certFingerprintHex,
            // The iPhone is the source of truth for file-transfer readiness. The
            // Watch now USES this to decide the per-turn file-delivery
            // instruction on its (spoken) converse turns, so it must carry the
            // READY-gate value — the same `fileTransferReadySnapshot(for:) != nil`
            // gate every capable dispatch surface uses (URL + credential present
            // AND the staged test passed), NOT the raw `available` flag, which
            // can read true while the credential is unreadable. In-actor
            // self-call, no `await`.
            fileTransferAvailable: fileLane != nil,
            // Carried for wire symmetry with the multi envelope (which is what a
            // modern Watch actually consumes — `WatchSessionManager` prefers the
            // multi key and only falls back here for a pre-multi iPhone). Same
            // posture as `fileTransferAvailable`, which the legacy single-apply
            // path also ignores.
            fileTransferLaneID: fileLane?.durableLaneID,
            // Per-ref RETURN capability, from that same lane read. The wrist
            // holds no file-server credential, so it cannot discover that a
            // server refuses `PROPFIND` and would otherwise name an output
            // folder nothing can ever read. Nil lane → `true` ("unstated"),
            // matching what the wrist's decoder assumes for an absent key.
            fileTransferReturnCapable: fileLane?.returnCapable ?? true,
            // The per-gateway delivery properties, from the SAME lane read as
            // the two fields above — a permission shipped beside a different
            // moment's readiness is exactly the pairing this single read exists
            // to prevent. Nil with no READY lane: "unstated", not "denied".
            fileTransferAutoDeliver: fileLane?.autoDeliver,
            fileTransferFilenamePolicy: fileLane?.filenamePolicy,
            activeSessionID: snapshot.activeSessionID,
            timestamp: Date().timeIntervalSinceReferenceDate
        )
    }

    /// Full multi-gateway Watch support. Build the
    /// MULTI-gateway envelope carrying EVERY configured backend's per-backend
    /// sub-envelope plus the default-backend pointer, stamped with a monotonic
    /// `Date().timeIntervalSinceReferenceDate`.
    ///
    /// With no backend configured this returns a TEARDOWN envelope if the user
    /// explicitly forgot their last gateway on this device, and nil otherwise —
    /// in which case `PhoneSessionManager` skips the `transferUserInfo` enqueue
    /// for the multi slot (mirroring the single-envelope skip). The empty branch
    /// below carries why an empty configured set cannot itself authorize the
    /// teardown.
    ///
    /// **This composer WRITES**: it disarms the teardown latch once the phone
    /// has gateways to courier again. That lives here rather than at a save site
    /// because this is the one place that always knows the answer — a gateway
    /// can also arrive by pairing import or a peer's iCloud sync, and a latch
    /// left armed would courier teardowns at every subsequent broadcast. The
    /// consequence is that any caller, including the Watch-initiated pull that
    /// shares `assembleSettingsPayload`, settles the latch as a side effect;
    /// that is safe (a non-empty configured set is exactly the state where the
    /// latch is spent) but it is not a pure read.
    ///
    /// Each sub-envelope is the SAME `RemoteAgentBroadcastEnvelope` the single
    /// broadcast uses, built from `remoteAgentSnapshot(for:)` so a backend
    /// carries its own url / token / cert. `activeSessionID` is the GLOBAL
    /// session slot (the session pointer is not per-backend), so
    /// each sub-envelope carries the same value, keeping it consistent with the
    /// single-envelope builder (which reads the same global slot).
    func currentRemoteAgentMultiEnvelope() -> RemoteAgentMultiBroadcastEnvelope? {
        let inventory = remoteAgentInventory()
        let configured = inventory.configuredRefs
        guard !configured.isEmpty else {
            // Nothing is configured. That alone says NOTHING about whether the
            // user deleted anything — it is equally the reading on a restored /
            // reinstalled device before iCloud KVS has downloaded, on a locked
            // Keychain before first unlock (the bearer predicate fails closed),
            // and whenever the custom roster has not yet synced (customs are
            // only enumerable THROUGH it). `activate()` broadcasts without
            // awaiting `performInitialSync`, so those windows are reachable in
            // practice. Inferring teardown here would wipe a healthy Watch.
            //
            // Only a recorded user action authorizes destruction.
            guard userClearedAllGateways() else { return nil }
            return RemoteAgentMultiBroadcastEnvelope(
                backends: [],
                // Still a valid non-empty ref (the decoder requires one):
                // `defaultRemoteAgentRef()` falls back to the built-in default
                // in a no-gateway state.
                defaultBackendRef: watchEffectiveDefaultRef().rawString,
                timestamp: Date().timeIntervalSinceReferenceDate,
                sessionPolicy: watchEffectiveSessionContinuationPolicy().rawValue,
                clearAll: true
                // `defaultBackendChosen` is deliberately omitted: a teardown says
                // nothing about a choice, and the wrist's own empty-roster arm
                // owns the copy for this state.
            )
        }
        // The phone has gateways to courier again, so the teardown latch has
        // served its purpose. Cleared HERE rather than at the save site because
        // this is the one place that always knows the answer — a gateway can
        // also arrive via pairing import or a peer's iCloud sync, and a latch
        // left armed would keep couriering teardowns at every broadcast.
        if userClearedAllGateways() {
            setUserClearedAllGateways(false)
        }
        // Snapshot the roster ONCE so each custom sub-envelope reads its name /
        // model / badge without re-walking the registry per ref.
        let customs = customGateways()
        // One timestamp for the outer envelope AND each sub-envelope (consistency
        // — a single broadcast carries one logical stamp, not N drifting `Date()`
        // reads).
        let now = Date().timeIntervalSinceReferenceDate
        // ONE resolve for both default slots: the ref and "is it a choice" must
        // describe the same moment, or the wrist could read a chosen flag beside
        // a ref from a different verdict.
        let watchDefault = watchEffectiveDefault()
        let subEnvelopes: [RemoteAgentBroadcastEnvelope] = configured.compactMap { ref in
            guard let snapshot = remoteAgentConfigurationSnapshot(for: ref) else {
                return nil
            }
            // Built-ins pass nil for all four custom display fields; a custom
            // pulls them from its roster entry (already loaded above).
            let custom: CustomGateway? = ref.customID.flatMap { id in
                customs.first { $0.id == id }
            }
            // ONE read per ref feeds BOTH file-lane wire fields (see the single
            // builder): the readiness flag and the lane identity must describe
            // the SAME lane or the wrist can stamp a turn with a lane its
            // request never referenced.
            let fileLane = fileTransferReadySnapshot(for: ref)
            return RemoteAgentBroadcastEnvelope(
                backendRef: ref.rawString,
                url: snapshot.url,
                name: custom?.name,
                // Model from the RESOLVED snapshot (mirrors the single-envelope
                // builder) so a built-in hosted backend's model (OpenRouter)
                // reaches the Watch; customs already mirror `gateway.model` via
                // the snapshot's `.custom` arm, so they're unchanged.
                model: snapshot.model,
                colorID: custom?.colorID,
                monogram: custom?.monogram,
                token: snapshot.token,
                authScheme: snapshot.authScheme,
                certFingerprintHex: snapshot.certFingerprintHex,
                // Per-ref READINESS — each sub-envelope carries ITS OWN ref's
                // READY-gate value (`fileTransferReadySnapshot(for:) != nil`, the
                // same gate every capable dispatch surface uses), unlike the
                // global `activeSessionID` slot, so the Watch decides the
                // per-turn file-delivery instruction per bound gateway. The raw
                // `available` flag can read true while the credential is
                // unreadable; the ready-gate can't. In-actor self-call.
                fileTransferAvailable: fileLane != nil,
                // Per-ref lane IDENTITY — what the wrist stamps onto the reply it
                // persists so a capable device's retroactive output scan can
                // prove which lane that turn belongs to. The wrist can't derive
                // it (the file-server credential never syncs there).
                fileTransferLaneID: fileLane?.durableLaneID,
                // Per-ref RETURN capability — the one file-lane fact the wrist
                // cannot measure for itself (it holds no file-server credential
                // and issues no absence witness), and the one that decides
                // whether naming an output folder on a wrist turn is useful or
                // strands the turn pointing at a directory nothing can list.
                fileTransferReturnCapable: fileLane?.returnCapable ?? true,
                // Per-ref delivery PROPERTIES, from the same lane read: what the
                // user permits this gateway to do, as opposed to what the server
                // is capable of. Nil with no READY lane means "unstated" — the
                // reader applies its own default rather than reading a missing
                // permission as a denial.
                fileTransferAutoDeliver: fileLane?.autoDeliver,
                fileTransferFilenamePolicy: fileLane?.filenamePolicy,
                activeSessionID: snapshot.activeSessionID,
                timestamp: now
            )
        }
        // `configured` already gated on URL-present (token AND url), so the
        // snapshot map should be lossless; if every snapshot somehow failed,
        // ship nothing rather than an empty-backends envelope.
        guard !subEnvelopes.isEmpty else {
            return nil
        }
        return RemoteAgentMultiBroadcastEnvelope(
            backends: subEnvelopes,
            // The Watch-EFFECTIVE default (its iPhone-set override iff still
            // configured, else the iPhone's device-local default) — NOT the
            // iPhone's own default. The wrist follows the iPhone unless the user
            // set a Watch-specific gateway from the iPhone (the Watch keeps no
            // settings UI). `watchDefaultOverrideRef()` withholds a dangling
            // override, so this never couriers a not-configured ref.
            defaultBackendRef: watchDefault.ref.rawString,
            timestamp: now,
            // The Watch-EFFECTIVE session-continuation policy (its iPhone-set
            // override if any, else the iPhone's own per-device policy). The
            // wrist follows the iPhone unless the user set a Watch-specific TTL
            // from the iPhone. Replaces the old KVS courier for this value.
            sessionPolicy: watchEffectiveSessionContinuationPolicy().rawValue,
            // Sent only as `false`, and only when the iPhone has no chosen
            // default at all — without it the wrist reads the compatibility
            // fallback as a choice and sends there.
            defaultBackendChosen: watchDefault.chosen ? nil : false,
            knownGatewayRefs: Array(inventory.allowanceRefs.map(\.rawString)).sorted(),
            freeGatewaySelection: gatewayFreeSelection(),
            requiresFreeGatewaySelection: !proAccess().hasProAccess && proAccess().hasExpiredSubscription
        )
    }

    // MARK: - iCloud Keychain migration (Part B2)

    /// Self-trigger the migration on first secret access in THIS process. Called
    /// at the top of every secret READ path (`getAPIKey`, `getRemoteAgentToken`,
    /// `activeSTTSnapshot`, `remoteAgentSnapshot`, `presetIDsWithStoredKey`)
    /// BEFORE the SecItem query — so a headless capture in the Shortcuts-intent
    /// or CarPlay process (which never runs the app's launch wiring) still
    /// migrates the old non-sync secret before the now-synchronizable-only read
    /// would miss it. The in-memory `didAttemptKeychainMigration` latch avoids
    /// re-reading the persistent flag on every secret access; the App Groups
    /// `keychainSyncMigratedKey` remains the real cross-process / cross-launch
    /// once-ever guard inside `migrateSecretsToICloudKeychain()`.
    private func ensureKeychainMigrated() {
        guard !didAttemptKeychainMigration else { return }
        migrateSecretsToICloudKeychain()
        // Latch the in-process fast path ONLY once the durable flag confirms a
        // complete pass. A pass that skipped items (Keychain locked
        // pre-first-unlock — headless intent / CarPlay launches) must retry on
        // the NEXT secret read in this process, else the sync-only reads would
        // miss keys migration never copied for the process's whole lifetime.
        if defaults.bool(forKey: Constants.keychainSyncMigratedKey) {
            didAttemptKeychainMigration = true
        }
    }

    // MARK: - Remote Agent multi-gateway migration (single-slot → per-backend)

    /// Self-trigger the single-slot → per-backend remote-agent migration on the
    /// first per-backend read in THIS process. Called at the top of every
    /// per-backend read (`getRemoteAgentToken(for:)`, `remoteAgentSnapshot(for:)`,
    /// `configuredRemoteAgentBackends()`, `defaultRemoteAgentBackend()`).
    ///
    /// MUST run AFTER `ensureKeychainMigrated()` — the keychain-sync migration
    /// makes the legacy token synchronizable, and this migration copies that
    /// synchronizable item into the per-backend slot. Every per-backend read
    /// calls `ensureKeychainMigrated()` immediately before this. The in-memory
    /// `didAttemptRemoteAgentMigration` latch avoids re-reading the persistent
    /// flag on every access; the App Groups `remoteAgentMultiGatewayMigratedKey`
    /// is the real cross-process / cross-launch once-ever guard inside the
    /// migration.
    private func ensureRemoteAgentMigrated() {
        guard !didAttemptRemoteAgentMigration else { return }
        didAttemptRemoteAgentMigration = true
        migrateRemoteAgentToPerBackend()
    }

    /// In-process latch around the synced → device-local default-backend
    /// migration. Called at the top of every default-pointer read (AFTER
    /// `ensureRemoteAgentMigrated()`, so a just-migrated single-slot install's
    /// promoted default is already in the App-Group slot and wins).
    private func ensureDefaultBackendDeviceLocalMigrated() {
        guard !didAttemptDefaultBackendDeviceLocalMigration else { return }
        didAttemptDefaultBackendDeviceLocalMigration = true
        migrateDefaultBackendToDeviceLocal()
    }

    /// Re-attempt a legacy-default seed that came back inconclusive. The
    /// in-process latch holds the migration to one attempt per launch, which is
    /// right for a migration and wrong for a seed that is WAITING for iCloud.
    /// Cheap: the persistent flag short-circuits the moment the question is
    /// settled.
    private func retryDeferredDefaultSeedIfPending() {
        guard !defaults.bool(forKey: Constants.remoteAgentDefaultBackendDeviceLocalMigratedKey) else {
            return
        }
        didAttemptDefaultBackendDeviceLocalMigration = false
        ensureDefaultBackendDeviceLocalMigrated()
    }

    /// One-time migration of the default-backend pointer from synced
    /// (App Groups + iCloud KVS) to **device-local** (App Groups only).
    /// LOCAL-WINS:
    ///   1. App Group already holds a valid `RemoteAgentRef.rawString` → keep it
    ///      (this device's existing choice). Mark migrated.
    ///   2. Else the legacy synced iCloud-KVS fossil, but ONLY when the gateway
    ///      it names can SEND at the moment it is read → copy it down once as the
    ///      seed. Mark migrated.
    ///   3. Else inconclusive → write nothing, and DO NOT mark migrated.
    ///
    /// WHY ARM 2 IS CONDITIONAL: nothing ever deletes that KVS value, so every
    /// fresh install on the account inherits whatever the default was on some
    /// device some time ago — including a gateway that is not set up any more.
    /// That is exactly how a restored iPad comes back pointing at a dead gateway
    /// beside five working ones, and how the pointer then survives forever.
    /// SEND-ABILITY, not evidence, is the bar here because nothing is DELETED on
    /// this path — the only question is whether to write a pointer down, and a
    /// pointer that cannot send is worth less than no pointer at all.
    ///
    /// WHY ARM 3 DOES NOT BURN THE ONE-SHOT: on a fresh install this runs on the
    /// FIRST default read, which easily precedes iCloud's initial download, so a
    /// perfectly good default reads dead before its URL and token have arrived.
    /// Burning the flag there would discard the user's real choice permanently.
    ///
    /// Leaving the flag unset is SELF-LIMITING, not an open loop: the moment this
    /// device acquires a pointer by ANY route (the silent single-gateway
    /// bootstrap in the resolver, the first-gateway bootstrap in
    /// `validateAndSaveRemoteAgent`, the user picking one) arm 1 fires and burns
    /// it. The in-process `didAttemptDefaultBackendDeviceLocalMigration` latch
    /// still holds it to one attempt per process, except where
    /// `retryDeferredDefaultSeedIfPending()` deliberately re-arms it.
    ///
    /// ACCEPTED LIMIT: KVS sync and iCloud Keychain sync are independent
    /// channels, so a token that lands after the last KVS notification leaves the
    /// flag unset with no further trigger. That degrades to `.selectionRequired`
    /// — the user is asked to choose — which is the designed behaviour, not a
    /// defect.
    ///
    /// Tolerant decode — an empty / unknown stored value never overwrites; a
    /// syntactically valid `custom_<uuid>` is preserved even if the roster
    /// hasn't hydrated yet. NEVER clears the active-conversation pointer (this is
    /// not a user re-point; the resolve-time default re-check forces a fresh
    /// thread if the pointer is stale). NEVER gates on `kvsSchemaVersion`.
    ///
    /// ORDERING: this must keep running AFTER `ensureKeychainMigrated()` /
    /// `ensureRemoteAgentMigrated()`, so `isRemoteAgentSendable` sees the per-ref
    /// slots those migrations seed. Do not reorder.
    private func migrateDefaultBackendToDeviceLocal() {
        guard !defaults.bool(forKey: Constants.remoteAgentDefaultBackendDeviceLocalMigratedKey) else {
            return
        }
        // 1. Local-wins: this device's own choice. The arm every existing device
        //    takes.
        if let local = defaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey),
           RemoteAgentRef(rawString: local) != nil {
            defaults.set(true, forKey: Constants.remoteAgentDefaultBackendDeviceLocalMigratedKey)
            return
        }
        // 2. Legacy synced fossil — inherited ONLY when the gateway it names can
        //    send right now.
        if iCloudAvailable,
           let stored = iCloudStore.string(forKey: Constants.remoteAgentDefaultBackendKVSKey),
           let ref = RemoteAgentRef(rawString: stored),
           isRemoteAgentSendable(ref) {
            defaults.set(stored, forKey: Constants.remoteAgentDefaultBackendKVSKey)
            defaults.set(true, forKey: Constants.remoteAgentDefaultBackendDeviceLocalMigratedKey)
            return
        }
        // 3. Inconclusive — no pointer, NO FLAG.
    }

    /// One-time, guarded migration copying the LEGACY single-slot remote-agent
    /// config (backend + URL + cert + Keychain token) into the new PER-BACKEND
    /// slots, then promoting the legacy backend to the default pointer.
    ///
    /// Legacy keys are KEPT (NOT deleted): a mid-migration second
    /// device that hasn't run this yet must still find the legacy token, so
    /// stranding it would break that device. This is a COPY, never a move.
    ///
    /// Flag-gating (partial-pass safety): the URL / cert / default-pointer
    /// copies are pure UserDefaults writes that always succeed. The ONLY
    /// failure-prone step is the Keychain token copy (locked keychain on a
    /// cold launch, or `errSecMissingEntitlement` on an unsigned build). So:
    ///   - No legacy backend (fresh install) → set flag, return.
    ///   - Legacy backend present, NO legacy token → copy URL/cert/default,
    ///     set flag (nothing keychain-gated to wait on).
    ///   - Legacy backend present, legacy token present → copy URL/cert/default,
    ///     attempt the token `SecItemAdd`; set the flag ONLY if the token copy
    ///     confirms (`errSecSuccess` OR `errSecDuplicateItem`). If the token
    ///     read/add fails (locked / unsigned), leave the flag UNSET so the next
    ///     launch retries — the idempotent URL/cert/default re-copies are
    ///     harmless.
    private func migrateRemoteAgentToPerBackend() {
        // Persistent once-ever guard.
        guard !defaults.bool(forKey: Constants.remoteAgentMultiGatewayMigratedKey) else {
            return
        }

        // No legacy backend configured = fresh install (or never set up). Mark
        // migrated so we don't re-scan every launch; no per-backend slots created.
        guard let legacyBackend = getRemoteAgentBackend() else {
            defaults.set(true, forKey: Constants.remoteAgentMultiGatewayMigratedKey)
            return
        }

        // Copy the pure-UserDefaults config (always succeeds). Idempotent — safe
        // to repeat on a retried partial pass.
        if let legacyURL = getRemoteAgentURL() {
            setRemoteAgentURL(legacyURL, for: legacyBackend)
        }
        if let legacyCert = getRemoteAgentCertFingerprint() {
            setRemoteAgentCertFingerprint(legacyCert, for: legacyBackend)
        }
        // Promote the legacy backend to the default pointer (the global active
        // gateway in the multi-gateway world). No-op-guarded internally.
        setDefaultRemoteAgentBackend(legacyBackend)

        // Token copy — the only keychain-gated step. Gate the flag on its outcome.
        let tokenCopySucceeded = copyLegacyRemoteAgentTokenToPerBackend(legacyBackend)
        if tokenCopySucceeded {
            defaults.set(true, forKey: Constants.remoteAgentMultiGatewayMigratedKey)
        }
        // else: leave the flag unset — next launch retries the (idempotent) pass.
    }

    /// Copy the legacy synchronizable bearer token (account
    /// `remoteAgentTokenKeychainAccount`) into the per-backend slot
    /// (`remoteAgentTokenKeychainAccount(for:)`) via `SecItemAdd`, tolerating
    /// `errSecDuplicateItem` (the per-backend item already arrived from another
    /// device). Does NOT delete the legacy item. Mirrors
    /// `migrateSingleSecret`, but reads the SYNCHRONIZABLE legacy item (the
    /// keychain-sync migration already promoted it) rather than a non-sync one.
    ///
    /// Returns:
    ///   - `true` when there was NO legacy token to copy (read returned
    ///     `errSecItemNotFound`) — nothing keychain-gated, so the caller may set
    ///     the migrated flag.
    ///   - `true` when the token copy confirmed (`errSecSuccess` /
    ///     `errSecDuplicateItem`).
    ///   - `false` on any other read/add failure (locked keychain, missing
    ///     entitlement) — the caller leaves the flag unset to retry next launch.
    private func copyLegacyRemoteAgentTokenToPerBackend(_ backend: RemoteAgentBackend) -> Bool {
        // Read the legacy synchronizable token.
        let readQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.remoteAgentTokenKeychainAccount,
            kSecAttrSynchronizable as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        let (readStatus, result) = secrets.copyMatching(readQuery)

        if readStatus == errSecItemNotFound {
            // No legacy token — nothing keychain-gated to wait on.
            return true
        }
        guard readStatus == errSecSuccess, let data = result as? Data else {
            // Locked keychain / unexpected failure — retry next launch.
            return false
        }

        // Add the per-backend synchronizable copy. Accessibility set at add time.
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Constants.remoteAgentTokenKeychainAccount(for: backend),
            kSecAttrSynchronizable as String: true,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: data
        ]
        let addStatus = secrets.add(addQuery)

        // errSecDuplicateItem → the per-backend item already arrived from another
        // device; treat as success. Legacy item is NOT deleted.
        return addStatus == errSecSuccess || addStatus == errSecDuplicateItem
    }

    /// Test-only seam: reset the in-process migration latch and run the
    /// multi-gateway migration synchronously, returning whether the persistent
    /// flag is set afterward. The `static let shared` singleton can't be
    /// reconstructed per test, and the in-memory latch fires once per process,
    /// so deterministic migration tests need this explicit re-run hook (mirrors
    /// the `defensiveSnapshotsFromBareObjects` test-seam posture on
    /// `ConversationStore`). NOT used by app code.
    func runRemoteAgentMigrationForTesting() -> Bool {
        ensureKeychainMigrated()
        didAttemptRemoteAgentMigration = false
        ensureRemoteAgentMigrated()
        return defaults.bool(forKey: Constants.remoteAgentMultiGatewayMigratedKey)
    }

    /// Test-only seam: reset ONLY the in-process multi-gateway migration latch
    /// (`didAttemptRemoteAgentMigration`) WITHOUT running the migration — the
    /// pure-reset counterpart to `runRemoteAgentMigrationForTesting()`. A test's
    /// `wipeRemoteAgentState()` clears the PERSISTENT
    /// `remoteAgentMultiGatewayMigratedKey` flag from App Groups; but the
    /// in-process latch survives across tests in one process (the `.shared`
    /// singleton is never reconstructed), so without this reset the migration
    /// stays "already-attempted" and the next per-backend read skips the
    /// re-evaluation that the cleared persistent flag is meant to re-enable.
    /// Resetting the latch lets the next per-backend read re-run the (now
    /// no-op, no legacy config) migration cleanly, restoring true per-test
    /// isolation. NOT used by app code.
    func resetRemoteAgentMigrationLatchForTesting() {
        didAttemptRemoteAgentMigration = false
    }

    /// One-time, guarded, idempotent migration that rewrites each device-local
    /// (non-synchronizable) STT API key + the gateway bearer token into a
    /// SYNCHRONIZABLE Keychain item so they flow across the user's
    /// iPhone/iPad/Mac via iCloud Keychain (E2E-encrypted, developer-blind).
    ///
    /// MUST run at launch BEFORE the first settings read, so the now-
    /// synchronizable steady-state queries (B1) never miss an un-migrated item.
    ///
    /// Mechanics per `Constants.keychainSyncMigratedKey`:
    ///   - Guard on the App Groups flag — return early once migrated.
    ///   - For the token (fixed account) and each `stt.apiKey.*` item: query
    ///     WITHOUT `kSecAttrSynchronizable` — the default isolates exactly the
    ///     old local-only items, auto-skipping any already-synced ones.
    ///   - Read value → `SecItemAdd` it as synchronizable (with
    ///     `kSecAttrAccessibleAfterFirstUnlock`, which is sync-compatible) →
    ///     on success delete the non-sync original.
    ///   - TOLERATE `errSecDuplicateItem` on the add: the sync item already
    ///     arrived from another device → treat as success and still delete the
    ///     local non-sync copy (without this the migration stalls).
    ///
    /// Notes (rationale):
    ///   - A synchronizable item is a DISTINCT keychain item from a non-sync one
    ///     with the same account — that is why a copy-then-delete is required,
    ///     not an in-place attribute flip.
    ///   - iCloud Keychain DISABLED on the device is a non-issue:
    ///     `SecItemAdd(synchronizable: true)` succeeds and the item stays local;
    ///     the OS begins syncing automatically if the user later enables it. No
    ///     fallback path needed.
    ///   - The Watch identity item + `WatchIdentityResolver` are NOT touched —
    ///     this only migrates the STT keys and the gateway token.
    func migrateSecretsToICloudKeychain() {
        // Idempotency guard — the flag is set only after a full pass below.
        guard !defaults.bool(forKey: Constants.keychainSyncMigratedKey) else {
            return
        }

        // Collect the accounts to migrate: the fixed token account + every
        // non-sync `stt.apiKey.*` account currently present. A failed
        // ENUMERATION (locked Keychain pre-first-unlock, IPC error) must not
        // pass for "no items" — that would set the durable flag below and
        // permanently strand un-migrated keys behind the sync-only reads.
        var complete = true
        var accounts: [String] = [Constants.remoteAgentTokenKeychainAccount]
        if let sttAccounts = nonSyncSTTKeyAccounts() {
            accounts.append(contentsOf: sttAccounts)
        } else {
            complete = false
        }

        for account in accounts where !migrateSingleSecret(account: account) {
            complete = false
        }

        // Set the durable flag ONLY after a definitively complete pass (every
        // item migrated or confirmed absent). A partial pass re-runs on the
        // next secret read / launch.
        if complete {
            defaults.set(true, forKey: Constants.keychainSyncMigratedKey)
        }
    }

    /// Enumerate the OLD non-synchronizable `stt.apiKey.*` Keychain accounts.
    /// Same enumeration shape as `presetIDsWithStoredKey()` but WITHOUT the
    /// `kSecAttrSynchronizable` attribute (the default isolates the un-migrated
    /// local-only items). Returns the full account strings (not preset IDs) so
    /// the migration can address each item directly. Nil = the enumeration
    /// itself FAILED (locked Keychain, IPC error) — the caller must treat the
    /// pass as incomplete; `errSecItemNotFound` is a confirmed-empty `[]`.
    private func nonSyncSTTKeyAccounts() -> [String]? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]

        let (status, result) = secrets.copyMatching(query)

        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return nil
        }
        var accounts: [String] = []
        let prefix = Constants.sttApiKeyKeychainAccount(for: "")
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  account.hasPrefix(prefix),
                  account.count > prefix.count else { continue }
            accounts.append(account)
        }
        return accounts
    }

    /// Migrate a single Keychain secret (by account) from non-sync to
    /// synchronizable. Reads the OLD non-sync item, adds a synchronizable copy,
    /// then deletes the non-sync original. Returns whether this account is
    /// DEFINITIVELY settled: migrated, or confirmed absent
    /// (`errSecItemNotFound`). False = a transient failure (locked Keychain,
    /// add error) — the caller must keep the migration flag unset so the pass
    /// re-runs. Never throws.
    private func migrateSingleSecret(account: String) -> Bool {
        // Read the OLD non-sync item explicitly (synchronizable: false).
        let readQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        let (readStatus, result) = secrets.copyMatching(readQuery)
        // Confirmed absent — nothing to migrate for this account.
        if readStatus == errSecItemNotFound { return true }
        // Locked Keychain / IPC error / undecodable payload — NOT settled.
        guard readStatus == errSecSuccess, let data = result as? Data else {
            return false
        }

        // Add a synchronizable copy. Accessibility must be set at add time.
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: true,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: data
        ]
        let addStatus = secrets.add(addQuery)

        // errSecDuplicateItem → the sync item already arrived from another
        // device; treat as success so we still delete the local non-sync copy.
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            return false
        }

        // Delete the non-sync original (it has been superseded by the sync copy).
        // A failed delete is not a migration failure — the sync copy exists, so
        // the account is settled; the stale non-sync original is inert (all
        // steady-state reads are sync-only).
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        _ = secrets.delete(deleteQuery)
        return true
    }

    // MARK: - Usage-history clear cutoff (App Groups + iCloud KVS)
    //
    // What makes "Clear usage history" account-wide without a sixth CloudKit
    // field. The ledger lives in the conversation store's own private mirror,
    // and a deletion there only reaches devices that are online to receive it —
    // a device that was offline through the clear still holds its rows and
    // would import them straight back afterwards. The CUTOFF is what travels:
    // every device that receives it stops counting rows at or before it
    // immediately, and purges them on its next dashboard load.
    //
    // MERGE RULE IS MAX, AND IT NEVER REGRESSES. Two devices clearing minutes
    // apart, or a stale KVS value arriving after a newer local one, must settle
    // on the LATER instant — taking the earlier would un-clear history the user
    // already cleared. That makes the value convergent with no ordering
    // guarantee from the transport, which is the only property KVS actually
    // offers.
    //
    // Stored as a reference-date interval (a `Double`) rather than a `Date`,
    // because that is what both stores carry natively.

    /// The instant usage history was last cleared through, or nil if it never
    /// was. Rows at or before it are excluded from every dashboard read; the
    /// store applies the exclusion, this only holds the value.
    func gatewayUsageClearedThrough() -> Date? {
        let local = Self.clearedThroughValue(defaults.object(forKey: Self.gatewayUsageClearedThroughKey))
        guard iCloudAvailable else { return local }
        let remote = Self.clearedThroughValue(
            iCloudStore.object(forKey: Self.gatewayUsageClearedThroughKey))
        guard let remote else { return local }
        guard let local else { return remote }
        return max(local, remote)
    }

    /// Move the cutoff forward to `date`, and report where it actually stands.
    /// A `date` at or before the stored value writes nothing and returns the
    /// stored one — the cutoff only ever advances.
    ///
    /// Dual-writes local + KVS so the exclusion is durable on this device
    /// before any sync happens, and posts `.settingsDidChangeRemotely` so an
    /// open dashboard reloads against the new cutoff.
    @discardableResult
    func advanceGatewayUsageClearedThrough(_ date: Date) -> Date {
        let current = gatewayUsageClearedThrough()
        guard current == nil || date > current! else { return current! }
        let interval = date.timeIntervalSinceReferenceDate
        defaults.set(interval, forKey: Self.gatewayUsageClearedThroughKey)
        if iCloudAvailable {
            iCloudStore.set(interval, forKey: Self.gatewayUsageClearedThroughKey)
        }
        postSettingsDidChangeRemotely()
        return date
    }

    /// Same key in both stores — the value is identical on either side, so
    /// there is nothing for a second key literal to disambiguate.
    private static let gatewayUsageClearedThroughKey = "gatewayUsageClearedThrough"

    /// A stored cutoff read back. Nil for an absent key AND for a
    /// non-positive interval: a zero is what a store returns for a key it does
    /// not have, and treating it as a cutoff would date every clear to 2001.
    private static func clearedThroughValue(_ raw: Any?) -> Date? {
        guard let interval = (raw as? NSNumber)?.doubleValue, interval > 0 else { return nil }
        return Date(timeIntervalSinceReferenceDate: interval)
    }

    // MARK: - Lifecycle (called by ConduckApp)

    /// Pull current iCloud KVS values into local App Groups UserDefaults.
    /// Called from `ConduckApp` `.task` on launch. On first launch of a
    /// second device, this hydrates settings from the cloud before any view
    /// reads from UserDefaults.
    ///
    /// Two tiers, split by the `iCloudAvailable` guard: the custom-gateway and
    /// custom-voice-endpoint reconciles run UNGATED first — they are pure cache
    /// reads, and they are the only cold-launch paths that land a peer's delete
    /// when the live KVS change notification was missed (app quit while
    /// `syncdefaultsd` applied the delta — no notification is replayed at next
    /// launch) or the ubiquity token is nil (iCloud Drive off) while KVS still
    /// syncs. Everything push-up-bearing stays behind the guard.
    func performInitialSync() async {
        iCloudStore.synchronize()
        _ = contentSyncPreferences.currentPreference()

        // UNGATED — see the tier note above and the method's own rationale.
        // POST when it adopted something: launch tasks and view-model loads
        // start independently, so a view model that read the stale roster
        // FIRST would otherwise never hear about this adoption — and the
        // activation catch-up can't repair it either, because by then the
        // stores already agree and its own change check stays quiet. A no-op
        // reconcile posts nothing, so a clean launch broadcasts nothing.
        //
        // BOTH rosters reconcile, and both verdicts are collected before the
        // post — written as two statements rather than one `||` so the
        // short-circuit cannot skip the voice pass on a launch where the
        // gateway pass already adopted something.
        let adoptedGateways = reconcileCustomGatewaysFromKVSCache()
        let adoptedVoiceEndpoints = reconcileCustomVoiceEndpointsFromKVSCache()
        if adoptedGateways || adoptedVoiceEndpoints {
            postSettingsDidChangeRemotely()
        }

        guard iCloudAvailable else { return }

        // Preferred language — iCloud wins when both have values (second
        // device adopts first device's preference). If only local has a
        // value, push it up so the other device can adopt it next sync.
        if let iCloudValue = iCloudStore.string(forKey: Constants.sttPreferredLanguageKVSKey),
           !iCloudValue.isEmpty {
            defaults.set(iCloudValue, forKey: Constants.preferredLanguageKey)
        } else if let localValue = defaults.string(forKey: Constants.preferredLanguageKey),
                  !localValue.isEmpty {
            iCloudStore.set(localValue, forKey: Constants.sttPreferredLanguageKVSKey)
        }

        // Active preset ID: iCloud wins when set (second device adopts the
        // first device's choice), mirrored into App Groups `defaults` so the
        // durable local read in `getActivePresetID()` is hydrated on first
        // launch. Identity sync is owned by `UserIdentityManager`, not us.
        //
        // Only what `admissibleSTTPresetID` resolves is mirrored — this runs on
        // EVERY launch, on a device whose local store may be empty, so it is the
        // widest of the three pointer-adoption paths. An unresolvable id is left
        // where it is rather than pushed over: the local value is not evidence
        // that the peer's choice is wrong, only that this build cannot render it.
        if let iCloudPreset = iCloudStore.string(forKey: Constants.sttActivePresetIDKVSKey),
           !iCloudPreset.isEmpty {
            if let admissible = admissibleSTTPresetID(iCloudPreset) {
                defaults.set(admissible, forKey: Constants.sttActivePresetIDKVSKey)
            }
        } else if let localPreset = defaults.string(forKey: Constants.sttActivePresetIDKVSKey),
                  !localPreset.isEmpty {
            iCloudStore.set(localPreset, forKey: Constants.sttActivePresetIDKVSKey)
        }

        // On-device Apple engine mode: iCloud wins when set (second device
        // adopts the first device's high-quality/dictation choice), mirrored
        // into App Groups `defaults` so the durable read in
        // `getAppleOnDeviceEngineMode()` is hydrated on first launch. Mirrors
        // the `sttActivePresetIDKVSKey` block above.
        if let iCloudEngine = iCloudStore.string(forKey: Constants.appleOnDeviceEngineModeKVSKey),
           !iCloudEngine.isEmpty {
            defaults.set(iCloudEngine, forKey: Constants.appleOnDeviceEngineModeKVSKey)
        } else if let localEngine = defaults.string(forKey: Constants.appleOnDeviceEngineModeKVSKey),
                  !localEngine.isEmpty {
            iCloudStore.set(localEngine, forKey: Constants.appleOnDeviceEngineModeKVSKey)
        }

        // Active TTS provider ID: iCloud wins when set, mirrored into App
        // Groups `defaults` so the durable read in `getActiveTTSProviderID()`
        // is hydrated on first launch. Mirrors the `sttActivePresetIDKVSKey`
        // block above. Per-provider voice (`tts.voice.*`) + model
        // (`tts.customModel.*`) overrides ride iCloud via the same dual-write
        // setters; their cold-launch hydration is handled in
        // `handleICloudChange` (prefix scans).
        if let iCloudTTS = iCloudStore.string(forKey: Constants.ttsActiveProviderIDKVSKey),
           !iCloudTTS.isEmpty {
            defaults.set(iCloudTTS, forKey: Constants.ttsActiveProviderIDKVSKey)
        } else if let localTTS = defaults.string(forKey: Constants.ttsActiveProviderIDKVSKey),
                  !localTTS.isEmpty {
            iCloudStore.set(localTTS, forKey: Constants.ttsActiveProviderIDKVSKey)
        }

        // Usage-history clear cutoff. NOT iCloud-wins like the pointers above —
        // MAX wins, in both directions, because an earlier cutoff can only
        // un-clear history the user already cleared. Settling both stores on
        // the merged value is also how a device that cleared while offline
        // publishes its cutoff on the next launch.
        let localClear = Self.clearedThroughValue(
            defaults.object(forKey: Self.gatewayUsageClearedThroughKey))
        let cloudClear = Self.clearedThroughValue(
            iCloudStore.object(forKey: Self.gatewayUsageClearedThroughKey))
        if let merged = [localClear, cloudClear].compactMap({ $0 }).max() {
            let interval = merged.timeIntervalSinceReferenceDate
            defaults.set(interval, forKey: Self.gatewayUsageClearedThroughKey)
            iCloudStore.set(interval, forKey: Self.gatewayUsageClearedThroughKey)
        }

        // Cold-launch backfill: an iOS install configured BEFORE the
        // remote-agent KVS dual-write shipped only has these in App Groups.
        // Push them up so the Watch's cold ControlWidget launch resolves the
        // gateway with no live envelope. Backend + URL + read-replies are the
        // KVS-eligible remote-agent settings (token = Keychain, fingerprint =
        // per-device App Groups — neither goes to KVS). Only writes when
        // KVS is empty AND local has a value (never clobbers a newer cloud value).
        if iCloudStore.string(forKey: Constants.remoteAgentBackendKey) == nil,
           let localBackend = defaults.string(forKey: Constants.remoteAgentBackendKey),
           !localBackend.isEmpty {
            iCloudStore.set(localBackend, forKey: Constants.remoteAgentBackendKey)
        }
        // Legacy single-slot URL is iCloud-wins, INBOUND ONLY: it must hydrate
        // back into local `defaults` on a reinstall / fresh device, since
        // `configuredRemoteAgentBackends()` gates on it. No push-up — see the
        // gateway-URL rationale below.
        if let iCloudURL = iCloudStore.string(forKey: Constants.remoteAgentURLKey),
           !iCloudURL.isEmpty {
            defaults.set(iCloudURL, forKey: Constants.remoteAgentURLKey)
        }

        // The default-backend pointer is now DEVICE-LOCAL (App Groups only) —
        // it is deliberately NOT synced here. The one-time seed from any legacy
        // synced KVS value happens in `migrateDefaultBackendToDeviceLocal()`;
        // after that, each device owns its own default and a late KVS write is
        // ignored.

        // Per-backend URL + model: iCloud-wins, HYDRATE-ONLY. A present KVS value
        // lands in local `defaults` (restoring the gateway on a reinstall or a
        // fresh device, where the App Group container was wiped but KVS still
        // holds the config).
        //
        // DELIBERATELY NO local→KVS push-up — same rule the file-server block
        // below states: a push-up cannot distinguish "configured while signed
        // out (push it)" from "deleted remotely while this device was offline
        // (must NOT push)". A device that was offline when a peer hit Forget
        // would resurrect the forgotten gateway into KVS on its next launch and
        // ping-pong it back to every device — the gateway the user removed
        // reappears everywhere. A signed-out-configured gateway simply stays
        // device-local until any config re-save dual-writes it.
        //
        // And DELIBERATELY NO delete-on-absence either. Silence at launch is not
        // evidence of a remote delete: KVS is empty on a device that has never
        // completed a first download (`synchronize()` does not wait for one), and
        // its local cache is reset by an iCloud account change — so treating
        // "absent" as "deleted" would wipe a gateway the user configured while
        // signed out the moment they sign in. A REMOTE DELETE arrives as a change
        // notification naming the key, which `handleICloudChange` acts on; that
        // notification is the evidence, and this pass has none.
        //
        // Per-backend token = Keychain (iCloud-Keychain-synced separately),
        // cert = per-device App Groups — neither goes to KVS.
        for backend in RemoteAgentBackend.allCases {
            let ref = RemoteAgentRef.builtin(backend)
            for key in [
                Constants.remoteAgentURLKey(for: backend),
                Constants.remoteAgentModelKey(for: ref),
                // Auth scheme rides along for the SAME reason the custom loop
                // below carries it: `.bearer`/`.none` is explicit per-ref state
                // (fail-closed auth — a missing token never implies keyless), so
                // a restored built-in without it demands a token that may not
                // exist, or sends none where one is required.
                Constants.remoteAgentAuthSchemeKey(for: ref)
            ] {
                if let iCloudValue = iCloudStore.string(forKey: key), !iCloudValue.isEmpty {
                    defaults.set(iCloudValue, forKey: key)
                }
            }
        }

        // Custom STT endpoint URL: iCloud-wins-then-push (parity with the
        // gateway URL above) — the iCloud value hydrates local `defaults` on a
        // reinstall / fresh device (where the App Group container was wiped but
        // KVS still holds the URL); else a local-only value is pushed up. The
        // cert fingerprint is a per-device pin (App Groups, no KVS) — NOT synced.
        if let iCloudCustomURL = iCloudStore.string(forKey: Constants.customSTTURLKey),
           !iCloudCustomURL.isEmpty {
            defaults.set(iCloudCustomURL, forKey: Constants.customSTTURLKey)
        } else if let localCustomURL = defaults.string(forKey: Constants.customSTTURLKey),
                  !localCustomURL.isEmpty {
            iCloudStore.set(localCustomURL, forKey: Constants.customSTTURLKey)
        }
        // Custom STT model + auth scheme: iCloud-wins-then-push (rides across
        // the user's devices alongside the URL).
        if let iCloudCustomModel = iCloudStore.string(forKey: Constants.customSTTModelKey),
           !iCloudCustomModel.isEmpty {
            defaults.set(iCloudCustomModel, forKey: Constants.customSTTModelKey)
        } else if let localCustomModel = defaults.string(forKey: Constants.customSTTModelKey),
                  !localCustomModel.isEmpty {
            iCloudStore.set(localCustomModel, forKey: Constants.customSTTModelKey)
        }
        if let iCloudCustomAuth = iCloudStore.string(forKey: Constants.customSTTAuthSchemeKey),
           !iCloudCustomAuth.isEmpty {
            defaults.set(iCloudCustomAuth, forKey: Constants.customSTTAuthSchemeKey)
        } else if let localCustomAuth = defaults.string(forKey: Constants.customSTTAuthSchemeKey),
                  !localCustomAuth.isEmpty {
            iCloudStore.set(localCustomAuth, forKey: Constants.customSTTAuthSchemeKey)
        }

        // PER-UUID custom-GATEWAY and custom-VOICE-ENDPOINT rosters + slots
        // hydrate in `reconcileCustomGatewaysFromKVSCache()` /
        // `reconcileCustomVoiceEndpointsFromKVSCache()`, which run UNGATED above
        // the account guard at the top of this method — see those methods for the
        // hydrate-only / no-push-up rationale.
        //
        // The voice block USED to live here, gated, and iCloud-wins-then-PUSH.
        // Both properties were bugs: gated, it never ran on the device that most
        // needs the catch-up (nil ubiquity token, KVS still syncing); pushing,
        // it republished a stale local roster from a device whose KVS cache had
        // not downloaded yet, resurrecting endpoints a peer had deleted.

        // FILE-SERVER config (`fileServer.url.*` / `fileServer.available.*` /
        // `fileServer.folderCapable.*`): iCloud-wins INBOUND hydration only,
        // prefix-scanned (suffixes are dynamic — see the shared
        // `Self.fileServerMirrored*Prefix` constants). Cold-launch counterpart
        // of the `handleICloudChange` mirror — a fresh/reinstalled device
        // hydrates the lane before any composer read, instead of waiting for
        // the first KVS change notification. DELIBERATELY NO local→KVS
        // push-up, unlike the remoteAgent URL blocks above: a push-up cannot
        // distinguish "configured while signed out (push it)" from "deleted
        // remotely while this device was offline (must NOT push)" — an
        // offline device relaunching after a peer's Forget would resurrect
        // the forgotten server into KVS and ping-pong it to every device.
        // A signed-out-configured lane simply stays device-local until any
        // config re-save dual-writes it (acceptable: that matches what the
        // peer devices already believe). The `testedLocally` seed MUST land
        // first: after a remote `available=true` is written into defaults, a
        // local `available=true` no longer proves this device tested locally.
        // Excluded by design: `fileServer.certFingerprint.*` (per-device pin,
        // never synced) + `fileServer.keepImagesInline.*` (retired legacy, mirror-banned)
        // + the local-only probe bookkeeping keys (`testedLocally.` /
        // `testedLocallyStamp.` / `folderProbeRevision.` /
        // `folderProbeAttempt.` — never in KVS). The stamp's exclusion is the
        // one that decides whether a fresh device fires automated requests: it
        // binds a proof to the server that proof was measured against, so
        // hydrating a peer's copy would arm probes on a device that has opened
        // no connection to that host at all.
        ensureFileServerTestedLocallySeeded()
        let iCloudSnapshot = iCloudStore.dictionaryRepresentation()
        for (key, value) in iCloudSnapshot
        where Self.fileServerMirroredStringPrefixes.contains(where: { key.hasPrefix($0) }) {
            if let string = value as? String, !string.isEmpty {
                defaults.set(string, forKey: key)
            }
        }
        for (key, value) in iCloudSnapshot
        where Self.fileServerMirroredBoolPrefixes.contains(where: { key.hasPrefix($0) }) {
            if let flag = value as? Bool {
                defaults.set(flag, forKey: key)
            }
        }

        // Diagnostic-only KVS schema marker: NEVER gate behavior
        // on this — readers tolerate missing/mismatched values.
        if iCloudStore.object(forKey: Constants.kvsSchemaVersionKey) == nil {
            iCloudStore.set(Constants.kvsSchemaVersion, forKey: Constants.kvsSchemaVersionKey)
        }

        // LAST. The legacy-default seed only inherits a fossil whose gateway can
        // SEND, so it has to run after every hydration loop above — the very
        // reads that make a restored device's gateways send-able in the first
        // place. An earlier attempt in this launch may have come back
        // inconclusive and left its one-shot flag unset; this is where that gets
        // a second look, with iCloud's initial download already applied.
        retryDeferredDefaultSeedIfPending()
    }

    /// Hydrate the custom-gateway roster + per-uuid slots from the local KVS
    /// cache. The cold-launch / foreground counterpart of `handleICloudChange`'s
    /// roster branch: a peer's Forget that arrived while this process was quit
    /// (or while the notification was dropped) exists ONLY as silently-applied
    /// KVS cache state, and this is the read that adopts it. Returns whether
    /// anything durable changed — roster bytes OR a per-uuid slot value — so
    /// callers post `settingsDidChangeRemotely` exactly when there is
    /// something for an open screen to react to, and never on a quiet pass.
    ///
    /// Read-only against KVS and deliberately NOT behind `iCloudAvailable` —
    /// reading the cache is always safe, and the nil-ubiquity-token device
    /// (iCloud Drive off, KVS still syncing) is precisely the one that needs
    /// this catch-up. Mirrors the custom voice-endpoint block in
    /// `performInitialSync` (the two are clones — see `persistedCustomGateways()`
    /// / `customVoiceEndpoints()`). Hydrate the ROSTER JSON first so a fresh
    /// device knows which gateway uuids exist; then hydrate each per-uuid
    /// URL + auth-scheme + model slot. Token = Keychain (iCloud-Keychain-synced
    /// separately); cert = per-device (App Groups, no KVS) — not synced;
    /// colour/monogram ride INSIDE the roster JSON.
    ///
    /// HYDRATE-ONLY, both halves. A push-up here is the resurrection bug: the
    /// roster is the index of which gateways exist, so a device whose KVS cache
    /// is empty (never downloaded, or reset by an iCloud account change) would
    /// re-publish its stale roster and bring back every gateway a peer had
    /// forgotten. An ABSENT KVS roster key is likewise never treated as a
    /// delete — signed-out devices keep their local roster untouched. And no
    /// destruction on a roster guess: vanished entries get their badge retired
    /// (`retireVanishedCustomGateways`, self-correcting if the roster catches
    /// up), never a `purgeGatewayOwnedSlots` or pointer clear — those stay on
    /// the explicit-delete and `.serverChange` paths.
    @discardableResult
    func reconcileCustomGatewaysFromKVSCache() -> Bool {
        #if DEBUG
        // Same seam as `handleICloudChange`: suspending suites drive the live
        // singleton and must not have real-KVS residue mirrored into their
        // controlled App-Group `defaults` mid-run.
        if iCloudSyncSuspendedForTesting { return false }
        #endif

        var changed = false
        let before = defaults.data(forKey: Constants.customGatewaysRegistryKey)
        // Adopt the KVS roster only when it DECODES. Bytes that don't — a
        // future schema, or plain corruption — must not overwrite the valid
        // local copy: both reads would then fail open to `[]` and every
        // gateway on this device would be retired as vanished. Undecodable
        // means "unknown", and unknown preserves local state; a valid encoded
        // `[]` still clears the last gateway.
        if let iCloudGatewayRoster = iCloudStore.data(forKey: Constants.customGatewaysRegistryKey),
           (try? JSONDecoder().decode([CustomGateway].self, from: iCloudGatewayRoster)) != nil {
            // Retire whatever this hydration is about to drop. A Forget on
            // ANOTHER device reaches here as a shrunken roster, and the outgoing
            // local entry is the last place that gateway's monogram and colour
            // exist — read it BEFORE the overwrite or its conversations lose
            // their badge on this device only.
            let previous = persistedCustomGateways()
            defaults.set(iCloudGatewayRoster, forKey: Constants.customGatewaysRegistryKey)
            retireVanishedCustomGateways(previous: previous, current: persistedCustomGateways())
            changed = defaults.data(forKey: Constants.customGatewaysRegistryKey) != before
        }
        let gatewayUUIDs = ((try? JSONDecoder().decode(
            [CustomGateway].self,
            from: defaults.data(forKey: Constants.customGatewaysRegistryKey) ?? Data()
        )) ?? []).map { $0.id }
        for uuid in gatewayUUIDs {
            let ref = RemoteAgentRef.custom(uuid)
            for key in [
                Constants.remoteAgentURLKey(for: ref),
                Constants.remoteAgentAuthSchemeKey(for: ref),
                Constants.remoteAgentModelKey(for: ref)
            ] {
                // A slot-only edit (peer changed a URL or auth scheme without
                // touching the roster) counts as a change too — the callers'
                // notification decision hangs on this verdict, and a silent
                // slot rewrite would leave open Settings screens stale.
                if let iCloudValue = iCloudStore.string(forKey: key), !iCloudValue.isEmpty,
                   defaults.string(forKey: key) != iCloudValue {
                    defaults.set(iCloudValue, forKey: key)
                    changed = true
                }
            }
        }
        return changed
    }

    /// Hydrate the custom voice-endpoint roster + per-uuid slots from the local
    /// KVS cache. Twin of `reconcileCustomGatewaysFromKVSCache()` above, and it
    /// exists for the same reason: a peer's delete that arrived while this
    /// process was quit (or whose notification was dropped) exists ONLY as
    /// silently-applied KVS cache state, and this is the read that adopts it.
    /// Returns whether anything durable changed — roster bytes OR a per-uuid
    /// slot — so callers post `settingsDidChangeRemotely` exactly when there is
    /// something for an open screen to react to.
    ///
    /// Read-only against KVS and deliberately NOT behind `iCloudAvailable`; see
    /// the gateway twin for the full rationale. HYDRATE-ONLY in both halves: the
    /// roster is the index of which endpoints exist, so a device whose KVS cache
    /// is empty (never downloaded, or reset by an iCloud account change) would
    /// re-publish its stale roster and bring back every endpoint a peer had
    /// deleted. An ABSENT KVS roster key is likewise never a delete — that is
    /// what a signed-out device reads.
    ///
    /// Cert is a per-device pin (App Groups, no KVS) — not synced. The per-uuid
    /// API key is the shared STT Keychain slot (iCloud-Keychain-synced
    /// separately). No pointer fallback here, mirroring the gateway rule that a
    /// roster GUESS never destroys stored state: retiring the active pointer is
    /// reserved for the explicit delete and the confirmed `.serverChange`.
    @discardableResult
    func reconcileCustomVoiceEndpointsFromKVSCache() -> Bool {
        #if DEBUG
        // Same seam as `handleICloudChange`: suspending suites drive the live
        // singleton and must not have real-KVS residue mirrored into their
        // controlled App-Group `defaults` mid-run.
        if iCloudSyncSuspendedForTesting { return false }
        #endif

        var changed = false
        let before = defaults.data(forKey: Constants.customVoiceEndpointsRegistryKey)
        // Adopt the KVS roster only when it DECODES. Bytes that don't — a
        // future schema, or plain corruption — must not overwrite the valid
        // local copy: both reads would then fail open to `[]`, which reads as
        // "this user has no voice endpoints". Undecodable means "unknown", and
        // unknown preserves local state; a valid encoded `[]` still clears the
        // last endpoint.
        if let iCloudRoster = iCloudStore.data(forKey: Constants.customVoiceEndpointsRegistryKey),
           (try? JSONDecoder().decode([CustomVoiceEndpoint].self, from: iCloudRoster)) != nil {
            defaults.set(iCloudRoster, forKey: Constants.customVoiceEndpointsRegistryKey)
            changed = defaults.data(forKey: Constants.customVoiceEndpointsRegistryKey) != before
        }
        let endpointUUIDs = ((try? JSONDecoder().decode(
            [CustomVoiceEndpoint].self,
            from: defaults.data(forKey: Constants.customVoiceEndpointsRegistryKey) ?? Data()
        )) ?? []).map { $0.id }
        for uuid in endpointUUIDs {
            for key in [
                Constants.customSTTURLKey(for: uuid),
                Constants.customSTTModelKey(for: uuid),
                Constants.customSTTAuthSchemeKey(for: uuid),
                Constants.customTTSModelKey(for: uuid)
            ] {
                // A slot-only edit (peer changed an endpoint's URL or model
                // without touching the roster) counts as a change too — the
                // callers' notification decision hangs on this verdict, and a
                // silent slot rewrite would leave open Settings screens stale.
                if let iCloudValue = iCloudStore.string(forKey: key), !iCloudValue.isEmpty,
                   defaults.string(forKey: key) != iCloudValue {
                    defaults.set(iCloudValue, forKey: key)
                    changed = true
                }
            }
        }
        return changed
    }

    /// Foreground catch-up: flush + adopt any KVS delta `syncdefaultsd` applied
    /// silently while the app was backgrounded (a long-lived macOS menu-bar
    /// process can miss the live change notification entirely). Covers BOTH
    /// synced rosters — custom gateways and custom voice endpoints. Posts
    /// `settingsDidChangeRemotely` ONLY when something actually changed — the
    /// post wakes `PhoneSessionManager` into a token-bearing Watch broadcast,
    /// which must not fire on every activation. Both reconciles run before the
    /// verdict is read, so neither can be short-circuited by the other.
    func catchUpSyncedRostersOnActivate() {
        iCloudStore.synchronize()
        let adoptedGateways = reconcileCustomGatewaysFromKVSCache()
        let adoptedVoiceEndpoints = reconcileCustomVoiceEndpointsFromKVSCache()
        if adoptedGateways || adoptedVoiceEndpoints {
            postSettingsDidChangeRemotely()
        }
    }

    // MARK: - Per-uuid key families

    /// NO ROSTER-DRIVEN ORPHAN SWEEP EXISTS, DELIBERATELY. A sweep that deletes
    /// every per-uuid key whose uuid is absent from the roster reads the roster
    /// through `persistedCustomGateways()` / `customVoiceEndpoints()`, and both
    /// are FAIL-OPEN: a `try?` decode failure and "no roster stored anywhere"
    /// both surface as `[]`, indistinguishable from "this user has no gateways".
    /// Feeding that into an irreversible both-stores deletion means one
    /// malformed record — or a roster clobbered by an `upsertCustomGateway` that
    /// itself read `[]` before iCloud delivered — erases every gateway's URL,
    /// model, auth scheme and file-server config from every one of the user's
    /// devices, with no journal and no undo.
    ///
    /// Losing the ROSTER alone is recoverable (the per-uuid config survives in
    /// both stores and returns with the roster); a sweep converts that into
    /// permanent loss. The collector is `purgeGatewayOwnedSlots(for:)` below,
    /// called from the delete path where the uuid is known for certain and the
    /// user asked for it. Historical litter from before that existed is cleaned
    /// out-of-band by `scripts/cleanup-orphan-slots.sh`, which prints what it
    /// would remove and requires confirmation.

    /// Key-family prefixes owned by the CUSTOM-GATEWAY roster
    /// (`remoteAgent.customGateways`). Suffix form is
    /// `RemoteAgentRef.storageKeySuffix` = `custom_<uuid-lowercased>`.
    ///
    /// Every prefix ends in a DOT on purpose: it is what keeps a family prefix
    /// from matching the legacy single-slot key it was derived from
    /// (`remoteAgent.url` is not `remoteAgent.url.`). Dropping a trailing dot
    /// here would put the migration-read slots in scope for deletion.
    static let gatewayOwnedKeyPrefixes = [
        "remoteAgent.url.", "remoteAgent.authScheme.", "remoteAgent.model.",
        "remoteAgent.certFingerprint.", "remoteAgent.transportHint.",
        "remoteAgent.lastChatSuccess.", streamOverridePrefix, coordinatorProfilePrefix,
        "fileServer.url.", "fileServer.available.", "fileServer.folderCapable.",
        "fileServer.certFingerprint.", "fileServer.testedLocally.",
        // A SEPARATE entry, not covered by the line above: the stamp key is
        // `fileServer.testedLocallyStamp.<suffix>`, and `testedLocally.` cannot
        // match it — the trailing dot that keeps these prefixes from swallowing
        // their neighbours is exactly what stops it. Without its own entry a
        // deleted custom gateway would leave its proof stamp behind for a uuid
        // that will never be reissued.
        "fileServer.testedLocallyStamp.",
        "fileServer.folderProbeRevision.", "fileServer.folderProbeAttempt.",
        "fileServer.keepImagesInline.",
        Constants.fileServerAutoDeliverKeyPrefix,
        Constants.fileServerFilenamePolicyKeyPrefix,
        Constants.imageHistoryPolicyKeyPrefix
    ]

    /// The subset of `gatewayOwnedKeyPrefixes` whose PRESENCE means the user
    /// really has something stored — what `hasRemovableRemoteAgentState` probes.
    /// Kept beside the wipe's own list so the two cannot drift; the subset
    /// relation is asserted in `RemoteAgentInventoryTests`.
    ///
    /// The excluded six (`available`, `folderCapable`, `testedLocally`, its
    /// identity stamp and the two `folderProbe*` counters) are DERIVED probe
    /// results, and — decisively — a built-in Forget WRITES them (`available =
    /// false`, `folderCapable = true`) rather than removing them. Probing those
    /// would leave every once-configured built-in permanently "removable",
    /// pinning a destructive button onto a gateway the user already forgot.
    ///
    /// `keepImagesInline.` is excluded for the same reason from the other
    /// direction: it is the RETIRED legacy bool, and only the custom-gateway
    /// prefix sweep erases it — `clearFileTransferConfig` (the built-in path)
    /// never does. A device upgraded from a build that wrote it would otherwise
    /// keep offering Forget on a built-in with nothing left to remove.
    ///
    /// `autoDeliver.` and `filenamePolicy.` are excluded on that same reasoning:
    /// only the custom-gateway sweep erases them, so probing them would pin a
    /// permanently-"removable" built-in the moment the user changed a delivery
    /// permission once.
    static let gatewayUserStateKeyPrefixes = [
        "remoteAgent.url.", "remoteAgent.authScheme.", "remoteAgent.model.",
        "remoteAgent.certFingerprint.", "remoteAgent.transportHint.",
        "remoteAgent.lastChatSuccess.", streamOverridePrefix, coordinatorProfilePrefix,
        "fileServer.url.", "fileServer.certFingerprint.",
        Constants.imageHistoryPolicyKeyPrefix
    ]

    /// Key-family prefixes owned by the CUSTOM-VOICE-ENDPOINT roster
    /// (`stt.customVoiceEndpoints`). Suffix form is the BARE lowercased uuid —
    /// no `custom_` prefix. Same trailing-dot rule as above: `stt.custom.url`
    /// (no dot) is the legacy singleton and must stay out of scope.
    /// `tts.customModel.<providerID>` is a DIFFERENT literal keyed by provider
    /// ID, not a uuid — correctly absent.
    private static let voiceEndpointOwnedKeyPrefixes = [
        "stt.custom.url.", "stt.custom.model.", "stt.custom.authScheme.",
        "stt.custom.certFingerprint.", "tts.custom.model."
    ]

    /// Every key in either store belonging to `uuid`'s per-uuid families.
    ///
    /// - Parameter customPrefixed: gateway families suffix as `custom_<uuid>`;
    ///   voice-endpoint families suffix as the bare `<uuid>`.
    ///
    /// The uuid is matched CASE-INSENSITIVELY. Production writes it lowercased
    /// (`RemoteAgentRef.rawString`, `Constants.customSTTURLKey(for:)` and
    /// siblings all call `.lowercased()`), while `UUID.uuidString` is uppercase
    /// — comparing the two raw is how a sweep decides that every LIVE gateway is
    /// an orphan and deletes the user's whole configuration off every device.
    private func perUUIDKeys(
        for uuid: UUID,
        prefixes: [String],
        customPrefixed: Bool
    ) -> Set<String> {
        let target = uuid.uuidString.lowercased()
        let allKeys = Set(defaults.dictionaryRepresentation().keys)
            .union(iCloudStore.dictionaryRepresentation().keys)
        return allKeys.filter { key in
            guard let prefix = prefixes.first(where: { key.hasPrefix($0) }) else { return false }
            var suffix = String(key.dropFirst(prefix.count))
            if customPrefixed {
                guard suffix.hasPrefix(RemoteAgentRef.customPrefix) else { return false }
                suffix = String(suffix.dropFirst(RemoteAgentRef.customPrefix.count))
            }
            return suffix.lowercased() == target
        }
    }

    /// Remove every per-uuid key belonging to a deleted custom gateway, from
    /// BOTH stores. Called by `deleteCustomGateway` so a delete collects its own
    /// litter at the one moment the uuid is known for certain and the user has
    /// asked for the removal — the only safe place to delete a key family.
    private func purgeGatewayOwnedSlots(for uuid: UUID) {
        for key in perUUIDKeys(for: uuid, prefixes: Self.gatewayOwnedKeyPrefixes, customPrefixed: true) {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
    }

    /// The voice-endpoint twin of `purgeGatewayOwnedSlots(for:)`: remove every
    /// per-uuid key belonging to a deleted custom voice endpoint, from BOTH
    /// stores. Called by `deleteCustomVoiceEndpoint(id:)`, i.e. under the same
    /// rule — the uuid is certain and the user asked for the removal.
    ///
    /// `customPrefixed: false` because these families suffix as the BARE uuid;
    /// the gateway families carry `custom_` first. The delete's own setters
    /// already clear the families they name one by one; this is the backstop for
    /// a family they miss, which is the same gap `purgeGatewayOwnedSlots` closes
    /// on the gateway side.
    private func purgeVoiceEndpointOwnedSlots(for uuid: UUID) {
        for key in perUUIDKeys(for: uuid, prefixes: Self.voiceEndpointOwnedKeyPrefixes, customPrefixed: false) {
            defaults.removeObject(forKey: key)
            iCloudStore.removeObject(forKey: key)
        }
    }

    // MARK: - KVS Observation

    /// Handle an external change to the ubiquitous store. Wired in `init` via
    /// the injected `KVSChangeSource`. Mirrors changed values into App Groups
    /// UserDefaults and posts `.settingsDidChangeRemotely` for view models to
    /// react.
    ///
    /// Takes a `KVSChange` VALUE rather than a `Notification`: production
    /// translates Apple's notification in `LiveKVSChangeSource`, and a test
    /// emits the event directly through `InMemoryUbiquitousStore
    /// .simulateRemoteChange(values:)` — so the inbound mirror is exercised
    /// deterministically, without signing or Apple sync timing.
    func handleICloudChange(_ change: KVSChange) {
        #if DEBUG
        // Suites that suspend iCloud (e.g. CustomVoiceEndpointMigrationTests) must
        // not have stale KVS ServerChange echoes mirrored into their controlled
        // App-Group `defaults` mid-run. No-op for non-suspending suites + production.
        if iCloudSyncSuspendedForTesting { return }
        #endif

        // Only process server changes or initial sync — quota-violation /
        // account-change notifications would re-fire all keys spuriously.
        guard change.reason.deliversRemoteValues else { return }
        let changedKeys = change.changedKeys

        // Snapshot BEFORE any mirroring below. A peer's Forget of a BUILT-IN has no
        // roster entry to vanish — it shows up only as the gateway's evidence
        // disappearing through the URL / auth-scheme / model mirrors. Only a
        // TRANSITION counts, which is why the value is captured here rather than
        // tested at the end: a pointer whose gateway has not arrived yet (restored
        // backup, KVS still downloading) is evidence-free the whole way through, and
        // treating that end state as a removal would delete it permanently — the
        // exact loss `lastUsedRemoteAgentRef()`'s ignore-but-retain policy exists to
        // prevent.
        //
        // Gated on the reason so the ONLY consumer's precondition is also this
        // capture's: `hasStoredRemoteAgentEvidence` runs the keychain + remote-agent
        // migrations and decodes the roster, and doing that on every unrelated
        // language or voice push would both waste the work and pull those migrations
        // ahead of the seeding step below, whose ordering is pinned by its own doc.
        var lastUsedBuiltInHadEvidence: RemoteAgentRef?
        var defaultBuiltInWasDefined: RemoteAgentRef?
        if case .serverChange = change.reason {
            // A confirmed peer replacement/Forget retires the device-local
            // role too. Initial hydration can be incomplete, so an unconfirmed
            // change only hides the role via its destination stamp.
            let prefix = "remoteAgent.url."
            for key in changedKeys where key.hasPrefix(prefix) {
                guard let ref = RemoteAgentRef(rawString: String(key.dropFirst(prefix.count))),
                      let old = defaults.string(forKey: key), old != iCloudStore.string(forKey: key)
                else { continue }
                clearCoordinatorProfile(for: ref)
            }
            lastUsedBuiltInHadEvidence = storedLastUsedRefIfEvidenced().flatMap { $0.isBuiltin ? $0 : nil }
            // Same capture, for the DEFAULT pointer — see the consumption site
            // near the end of this method for why the default needs its own and
            // why it uses the narrower definition test.
            defaultBuiltInWasDefined = storedDefaultBuiltInIfDefined()
        }

        // The `testedLocally` seed must land BEFORE the fileServer mirror below
        // can write a remote `available=true` into defaults — after that write,
        // a local `available=true` no longer proves this device tested locally.
        ensureFileServerTestedLocallySeeded()

        var didChange = false

        if changedKeys.contains(Constants.sttPreferredLanguageKVSKey) {
            if let value = iCloudStore.string(forKey: Constants.sttPreferredLanguageKVSKey),
               !value.isEmpty {
                defaults.set(value, forKey: Constants.preferredLanguageKey)
            } else {
                defaults.removeObject(forKey: Constants.preferredLanguageKey)
            }
            didChange = true
        }

        // Mirror a remote active-preset change into App Groups `defaults`
        // (same key literal) so the durable local read in `getActivePresetID()`
        // reflects the cloud value — matches the `sttPreferredLanguageKVSKey`
        // block above. Surfaces the change so observers (e.g.,
        // PhoneSessionManager re-broadcast) react.
        //
        // The incoming id must RESOLVE TO A VENDOR ROW — the shared
        // `admissibleSTTPresetID` gate, which this path shares with
        // `performInitialSync()` and the iCloud arm of `getActivePresetID()`.
        // Mirroring an unresolvable id verbatim would hand a config no screen can
        // show the microphone with no tap on this device at all; refusing leaves
        // the local pointer standing.
        if changedKeys.contains(Constants.sttActivePresetIDKVSKey) {
            if let value = iCloudStore.string(forKey: Constants.sttActivePresetIDKVSKey),
               !value.isEmpty {
                if let admissible = admissibleSTTPresetID(value) {
                    defaults.set(admissible, forKey: Constants.sttActivePresetIDKVSKey)
                    didChange = true
                }
            } else {
                defaults.removeObject(forKey: Constants.sttActivePresetIDKVSKey)
                didChange = true
            }
        }

        // Mirror a remote on-device Apple engine-mode change into App Groups
        // `defaults` (same key literal) so the durable read in
        // `getAppleOnDeviceEngineMode()` reflects the cloud value — matches the
        // `sttActivePresetIDKVSKey` block above. Without this, a second device's
        // already-open Settings Voice→Apple row stays stale until a manual
        // refresh, and the local-defaults fast path is never hydrated.
        if changedKeys.contains(Constants.appleOnDeviceEngineModeKVSKey) {
            if let value = iCloudStore.string(forKey: Constants.appleOnDeviceEngineModeKVSKey),
               !value.isEmpty {
                defaults.set(value, forKey: Constants.appleOnDeviceEngineModeKVSKey)
            } else {
                defaults.removeObject(forKey: Constants.appleOnDeviceEngineModeKVSKey)
            }
            didChange = true
        }

        if changedKeys.contains(GatewayFreeSelection.storageKey) {
            if let data = iCloudStore.data(forKey: GatewayFreeSelection.storageKey) {
                defaults.set(data, forKey: GatewayFreeSelection.storageKey)
            } else { defaults.removeObject(forKey: GatewayFreeSelection.storageKey) }
            didChange = true
        }

        // Mirror a remote active-TTS-provider change into App Groups `defaults`
        // so the durable read in `getActiveTTSProviderID()` reflects the cloud
        // value — matches the `sttActivePresetIDKVSKey` block above.
        if changedKeys.contains(Constants.ttsActiveProviderIDKVSKey) {
            if let value = iCloudStore.string(forKey: Constants.ttsActiveProviderIDKVSKey),
               !value.isEmpty {
                defaults.set(value, forKey: Constants.ttsActiveProviderIDKVSKey)
            } else {
                defaults.removeObject(forKey: Constants.ttsActiveProviderIDKVSKey)
            }
            didChange = true
        }

        // Mirror a remote usage-clear cutoff — MAX only. A peer's clear must
        // take effect here immediately, and a stale or REMOVED remote value
        // must never move the cutoff backwards: this device would start
        // counting rows the user already cleared, and would then re-publish
        // that regression to everyone else.
        if changedKeys.contains(Self.gatewayUsageClearedThroughKey),
           let remoteClear = Self.clearedThroughValue(
            iCloudStore.object(forKey: Self.gatewayUsageClearedThroughKey)) {
            let localClear = Self.clearedThroughValue(
                defaults.object(forKey: Self.gatewayUsageClearedThroughKey))
            if localClear == nil || remoteClear > localClear! {
                defaults.set(remoteClear.timeIntervalSinceReferenceDate,
                             forKey: Self.gatewayUsageClearedThroughKey)
                didChange = true
            }
        }

        // Mirror a remote Watch read-aloud toggle change into App Groups
        // `defaults` so the durable read in `getWatchReadRepliesAloud()`
        // reflects the cloud value (keeps a second iPhone/iPad's Settings
        // toggle honest — the key is an iPhone→Watch courier, KVS-written by
        // iOS only). Bool variant of the blocks above: presence-check, then
        // `bool(forKey:)`.
        if changedKeys.contains(Constants.watchReadRepliesAloudKey) {
            if iCloudStore.object(forKey: Constants.watchReadRepliesAloudKey) != nil {
                defaults.set(iCloudStore.bool(forKey: Constants.watchReadRepliesAloudKey),
                             forKey: Constants.watchReadRepliesAloudKey)
            } else {
                defaults.removeObject(forKey: Constants.watchReadRepliesAloudKey)
            }
            didChange = true
        }

        // Mirror remote per-provider TTS VOICE overrides (`tts.voice.*`) into
        // App Groups `defaults` so the durable read in
        // `getTTSVoice(forProviderID:)` reflects the cloud value. The suffix is
        // the provider ID, so scan the changed-key prefix (matches the
        // `stt.customModel.*` block below).
        let ttsVoicePrefix = Constants.ttsVoiceKey(for: "")
        for key in changedKeys where key.hasPrefix(ttsVoicePrefix) {
            if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            didChange = true
        }

        // Mirror remote per-provider TTS MODEL overrides (`tts.customModel.*`)
        // into App Groups `defaults` so the durable read in
        // `getTTSCustomModel(forProviderID:)` reflects the cloud value. The
        // suffix is the provider ID → prefix-scan (matches the `tts.voice.*` +
        // `stt.customModel.*` blocks). `tts.customModel.` is disjoint from both
        // `tts.voice.` and `stt.customModel.`, so no double-handling.
        let ttsCustomModelPrefix = Constants.ttsCustomModelKey(for: "")
        for key in changedKeys where key.hasPrefix(ttsCustomModelPrefix) {
            if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            didChange = true
        }

        // Mirror remote per-ref IMAGE-HISTORY POLICY changes
        // (`imageHistory.policy.*`) into App Groups `defaults` so the durable
        // read in `getImageHistoryPolicy(for:)` reflects the cloud value. The
        // suffix is the ref's storage-key suffix → prefix-scan (matches the
        // `tts.voice.*` block above). The retired legacy bool
        // (`fileServer.keepImagesInline.*`) never had an inbound mirror — only
        // the new key syncs both ways.
        for key in changedKeys where key.hasPrefix(Constants.imageHistoryPolicyKeyPrefix) {
            if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            didChange = true
        }

        // The default-backend pointer is DEVICE-LOCAL now: a remote KVS change of
        // `remoteAgentDefaultBackendKVSKey` is deliberately IGNORED (no mirror, no
        // cross-device active-pointer clear). Each device owns its own default;
        // the only KVS read is the one-time legacy seed in
        // `migrateDefaultBackendToDeviceLocal()`.

        // Mirror remote per-backend URL changes into App Groups `defaults` so
        // the durable read in `getRemoteAgentURL(for:)` (and the Watch cold
        // launch) reflects the cloud value.
        // Auth scheme is mirrored alongside the URL: the custom-gateway scan
        // below is prefix-based on `custom_`, so built-in suffixes provably
        // never match it and would otherwise have NO inbound path at all. That
        // gap is user-visible — flip OpenClaw to keyless on one device and every
        // peer keeps demanding a token that no longer exists, while the URL
        // change that accompanied it syncs fine, so the gateway looks correct on
        // both devices and works on one.
        for backend in RemoteAgentBackend.allCases {
            let ref = RemoteAgentRef.builtin(backend)
            for key in [
                Constants.remoteAgentURLKey(for: backend),
                Constants.remoteAgentAuthSchemeKey(for: ref)
            ] where changedKeys.contains(key) {
                if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
                didChange = true
            }
        }

        // Mirror remote per-ref MODEL changes (`remoteAgent.model.*`) into App
        // Groups `defaults` so the durable read in `getRemoteAgentModel(for:)`
        // reflects the cloud value. Prefix-scanned because the suffix is the
        // ref's storage-key suffix (a custom gateway carries a uuid), matching
        // the `imageHistory.policy.*` block above.
        //
        // Without this, a REMOVAL never landed: OpenRouter's URL is app-fixed,
        // so a stale model alone keeps `hasStoredRemoteAgentEvidence` true and
        // the gateway reads half-configured forever on every peer device.
        for key in changedKeys where key.hasPrefix(Constants.remoteAgentModelKeyPrefix) {
            if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            didChange = true
        }

        // Mirror remote custom STT endpoint URL / model / auth-scheme changes
        // into App Groups `defaults` (same key literals) so the durable reads
        // in `getCustomSTTURL()` / `getCustomSTTModel()` / `getCustomSTTAuthScheme()`
        // reflect the cloud value — matches the per-backend URL block above.
        // The cert fingerprint is a per-device pin (no KVS) and is not mirrored.
        for key in [Constants.customSTTURLKey, Constants.customSTTModelKey, Constants.customSTTAuthSchemeKey] {
            if changedKeys.contains(key) {
                if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
                didChange = true
            }
        }

        // Mirror remote per-preset custom MODEL overrides (`stt.customModel.*`)
        // into App Groups `defaults` so the durable read in
        // `getCustomModel(forPresetID:)` reflects the cloud value. The suffix
        // is the preset ID, so scan the changed-key prefix rather than a fixed
        // list (matches the per-backend loop's intent).
        let customModelPrefix = Constants.sttCustomModelKey(for: "")
        for key in changedKeys where key.hasPrefix(customModelPrefix) {
            if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            didChange = true
        }

        // Mirror remote PER-UUID custom voice-endpoint URL / STT-model /
        // auth-scheme / TTS-model changes (`stt.custom.url.<uuid>` etc.) into App
        // Groups `defaults` so the durable per-uuid reads reflect the cloud value.
        // The DOTTED prefixes (note the trailing ".") are DISJOINT from the bare
        // singleton keys (`stt.custom.url` has no trailing dot) handled above, so
        // no double-handling. Cert is per-device (App Groups, no KVS) — not here.
        let customEndpointDottedPrefixes = [
            Constants.customSTTURLKey + ".",
            Constants.customSTTModelKey + ".",
            Constants.customSTTAuthSchemeKey + ".",
            Constants.customTTSModelKey + "."
        ]
        for key in changedKeys where customEndpointDottedPrefixes.contains(where: { key.hasPrefix($0) }) {
            if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            didChange = true
        }

        // Re-mirror the custom voice-endpoint ROSTER JSON on change so the
        // App Groups copy reflects the cloud value (a second device adds,
        // renames or DELETES an endpoint). `customVoiceEndpoints()` also reads
        // KVS as a fallback, but mirroring locally keeps the durable read cheap
        // + cross-process. Twin of the custom-gateway roster branch below.
        if changedKeys.contains(Constants.customVoiceEndpointsRegistryKey) {
            let rosterBytesBefore = defaults.data(forKey: Constants.customVoiceEndpointsRegistryKey)
            // Three inbound shapes, three verdicts: decodable Data = adopt;
            // key genuinely ABSENT = deletion (this is a notification that
            // NAMED the key, so absence is an intentional signal here, unlike
            // the launch reconcile); present but undecodable or wrong-typed =
            // UNKNOWN — preserve local state, because writing it through would
            // fail both roster reads open to `[]` and read as "no endpoints".
            // `data(forKey:)` alone can't tell absent from wrong-typed —
            // `object(forKey:)` is the existence check.
            var adoptedAuthoritativeRoster = false
            if let data = iCloudStore.data(forKey: Constants.customVoiceEndpointsRegistryKey) {
                if (try? JSONDecoder().decode([CustomVoiceEndpoint].self, from: data)) != nil {
                    defaults.set(data, forKey: Constants.customVoiceEndpointsRegistryKey)
                    adoptedAuthoritativeRoster = true
                }
            } else if iCloudStore.object(forKey: Constants.customVoiceEndpointsRegistryKey) == nil {
                defaults.removeObject(forKey: Constants.customVoiceEndpointsRegistryKey)
                adoptedAuthoritativeRoster = true
            }
            // A peer's delete also has to retire this device's active pointers.
            //
            // `.serverChange` ONLY, and END-STATE (is the pointer's uuid in the
            // roster this event delivered?) rather than a previous-vs-current
            // transition, for the same reasons the gateway branch below states:
            // an initial-sync change can carry a roster older than an endpoint
            // this device just created, and an activation catch-up can adopt
            // the same shrink moments before this queued notification runs —
            // which erases the transition but not the confirmation, and the
            // confirmation is what authorizes the retirement. Guarded on
            // `adoptedAuthoritativeRoster` so an undecodable delivery retires
            // nothing.
            //
            // Unlike the gateway's last-used pointer, this one is NOT merely
            // ignored while it dangles: `getActivePresetID()` returns the local
            // string verbatim and `getActiveTTSProviderID()` gates neither arm,
            // so the stale id keeps resolving — see `retireActiveVoicePointers`.
            if case .serverChange = change.reason, adoptedAuthoritativeRoster {
                let surviving = Set(customVoiceEndpoints().map(\.id))
                if let pointed = STTProvider.customEndpointUUID(fromPresetID: getActivePresetID()),
                   !surviving.contains(pointed) {
                    retireActiveVoicePointers(for: pointed)
                }
                if let pointed = TTSProvider.customEndpointUUID(fromProviderID: getActiveTTSProviderID()),
                   !surviving.contains(pointed) {
                    retireActiveVoicePointers(for: pointed)
                }
            }
            // Only when the bytes actually moved. An activation catch-up can
            // adopt this same delta moments before the queued notification
            // lands here; an unconditional flag would then re-post and fire a
            // second token-bearing Watch broadcast for nothing.
            if defaults.data(forKey: Constants.customVoiceEndpointsRegistryKey) != rosterBytesBefore {
                didChange = true
            }
        }

        // Mirror remote PER-CUSTOM-GATEWAY URL + auth-scheme changes
        // (`remoteAgent.url.custom_<uuid>` / `remoteAgent.authScheme.custom_<uuid>`)
        // into App Groups `defaults`. The built-in URL loop above enumerates only
        // `RemoteAgentBackend.allCases`, so customs need a prefix scan. The
        // `custom_` segment is provably disjoint from the built-in `openclaw` /
        // `hermes` suffixes, so no double-handling. Token = Keychain, cert =
        // per-device (no KVS) — neither mirrored here.
        let customGatewayURLPrefix = "remoteAgent.url." + RemoteAgentRef.customPrefix
        let customGatewayAuthPrefix = "remoteAgent.authScheme." + RemoteAgentRef.customPrefix
        for key in changedKeys where key.hasPrefix(customGatewayURLPrefix) || key.hasPrefix(customGatewayAuthPrefix) {
            if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            didChange = true
        }

        // Re-mirror the custom-GATEWAY roster JSON on change so the App Groups
        // copy reflects the cloud value (a second device adds/renames/deletes a
        // gateway) and `customGateways()` reloads. Mirrors the voice-endpoint
        // roster branch above. Without this, a roster-only KVS push never flips
        // `didChange`, so `.settingsDidChangeRemotely` never posts and the open
        // Settings screen never reloads — the original cross-device-sync gap.
        if changedKeys.contains(Constants.customGatewaysRegistryKey) {
            // Same reason as the cold-launch hydrate: snapshot before the
            // overwrite so a peer's Forget retires the badge here too, instead
            // of blanking the rows of conversations this device still holds.
            let previousRoster = persistedCustomGateways()
            let rosterBytesBefore = defaults.data(forKey: Constants.customGatewaysRegistryKey)
            // Three inbound shapes, three verdicts: decodable Data = adopt;
            // key genuinely ABSENT = deletion (this is a notification that
            // NAMED the key, so absence is an intentional signal here, unlike
            // the launch reconcile); present but undecodable or wrong-typed =
            // UNKNOWN — preserve local state, because writing it through would
            // fail both roster reads open to `[]` and retire every gateway.
            // `data(forKey:)` alone can't tell absent from wrong-typed —
            // `object(forKey:)` is the existence check.
            var adoptedAuthoritativeRoster = false
            if let data = iCloudStore.data(forKey: Constants.customGatewaysRegistryKey) {
                if (try? JSONDecoder().decode([CustomGateway].self, from: data)) != nil {
                    defaults.set(data, forKey: Constants.customGatewaysRegistryKey)
                    adoptedAuthoritativeRoster = true
                }
            } else if iCloudStore.object(forKey: Constants.customGatewaysRegistryKey) == nil {
                defaults.removeObject(forKey: Constants.customGatewaysRegistryKey)
                adoptedAuthoritativeRoster = true
            }
            let currentRoster = persistedCustomGateways()
            retireVanishedCustomGateways(previous: previousRoster, current: currentRoster)
            // A peer's Forget also retires the gateway as this device's new-chat
            // pre-selection, because a custom UUID can be recreated and the stale
            // pointer would then name a different server.
            //
            // `.serverChange` ONLY — deliberately narrower than the badge retire
            // above. An initial-sync change can deliver a roster older than a
            // gateway this device just created, which is indistinguishable from a
            // Forget. The badge retire tolerates that guess because a wrong record
            // is invisible and self-prunes; discarding the last-used pointer has no
            // such undo, and losing it silently is exactly the failure the
            // ignore-but-retain policy in `lastUsedRemoteAgentRef()` exists to
            // avoid.
            //
            // The check is END-STATE (is the pointer's uuid in the roster this
            // event delivered?), not a previous-vs-current transition: an
            // activation catch-up can adopt the same shrink moments before this
            // queued notification runs, and the transition is gone by the time
            // the confirmed `.serverChange` arrives — but the confirmation is
            // what authorizes the clear. Guarded on `adoptedAuthoritativeRoster`
            // so an undecodable delivery clears nothing.
            if case .serverChange = change.reason, adoptedAuthoritativeRoster {
                let surviving = Set(currentRoster.map(\.id))
                for gateway in previousRoster where !surviving.contains(gateway.id) {
                    clearCoordinatorProfile(for: gateway.ref)
                }
                if let raw = defaults.string(forKey: Constants.remoteAgentLastUsedBackendKey),
                   let pointed = RemoteAgentRef(rawString: raw),
                   let pointedID = pointed.customID,
                   !surviving.contains(pointedID) {
                    clearLastUsedRemoteAgentRefIfPointing(at: pointed)
                }
            }
            // Only when the bytes actually moved. An activation catch-up can
            // adopt this same delta moments before the queued notification
            // lands here; an unconditional flag would then re-post and fire a
            // second token-bearing Watch broadcast for nothing.
            if defaults.data(forKey: Constants.customGatewaysRegistryKey) != rosterBytesBefore {
                didChange = true
            }
        }

        // Mirror remote FILE-SERVER config changes (`fileServer.url.*` /
        // `fileServer.filenamePolicy.*` / `fileServer.available.*` /
        // `fileServer.folderCapable.*` / `fileServer.autoDeliver.*`) into App
        // Groups `defaults` so the durable reads (`getFileServerURL`,
        // `getFileTransferAvailable`, `getFileServerFolderCapable`,
        // `getFileServerAutoDeliver`, `getFileServerFilenamePolicy` — all but
        // the first read defaults ONLY) reflect the cloud value. Without this, a
        // second device holds URL + credential (KVS fallback + iCloud
        // Keychain) but never `available` → `fileTransferReadySnapshot` stays
        // nil and uploads silently skip until the user re-runs Test Connection
        // there. Suffixes are dynamic (`custom_<uuid>`) → prefix scans over
        // the SHARED `Self.fileServerMirrored*Prefixes` lists (one source of
        // truth with the `performInitialSync` hydration; the mirror-ban
        // rationale lives on those constants).
        for prefix in Self.fileServerMirroredStringPrefixes {
            for key in changedKeys where key.hasPrefix(prefix) {
                if let value = iCloudStore.string(forKey: key), !value.isEmpty {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
                didChange = true
            }
        }

        // Bool variant of the block above (presence-check, then `bool(forKey:)`
        // — matches the `watchReadRepliesAloudKey` block). `available=true`
        // arriving here means ANOTHER device passed the staged test; this
        // device adopts the verdict (the flag was dual-written to KVS for
        // exactly this since day one). An optional pin is per-device (never
        // synced), so a rotated-but-still-trusted cert this device hasn't
        // re-pinned degrades to a VISIBLE per-upload failure on this device —
        // strictly better than the silent-off lane this mirror fixes.
        // `testedLocally` stays false and no identity stamp is written:
        // adoption is not local proof (the pair gates the silent re-probes, not
        // uploads). A peer repointing the lane travels through this same block
        // as a plain `fileServer.url.*` change, and the stamp it leaves
        // unmatched is what withdraws any proof this device still held — the
        // arriving URL simply stops equalling the one that was measured here.
        for prefix in Self.fileServerMirroredBoolPrefixes {
            for key in changedKeys where key.hasPrefix(prefix) {
                if iCloudStore.object(forKey: key) != nil {
                    defaults.set(iCloudStore.bool(forKey: key), forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
                didChange = true
            }
        }

        // The built-in half of "a peer forgot this gateway" (the custom half is the
        // roster-diff above): evidence that was present when this change arrived is
        // gone now, so the pre-selection is retired for the same reason — built-in
        // refs are reused when the lane is set up again, and a surviving pointer
        // would name a different server than the one the user last chose.
        //
        // `.serverChange` only, matching the custom branch: an initial-sync change
        // can deliver state older than this device's own setup, which is
        // indistinguishable from a removal.
        if case .serverChange = change.reason,
           let ref = lastUsedBuiltInHadEvidence,
           !hasStoredRemoteAgentEvidence(ref) {
            clearLastUsedRemoteAgentRef()
        }

        // The DEFAULT pointer's version of the same event, and the one gap the
        // local Forget paths do not cover: `clearRemoteAgent` re-points the
        // default when the user forgets a gateway HERE, and `deleteCustomGateway`
        // does the same for a custom — but a peer's Forget arrives as bare key
        // removals, so the pointer was left naming a built-in with nothing behind
        // it. `defaultRemoteAgentRef()` then honours it forever (built-ins are
        // exempt from its self-heal by design), and every headless capture minted
        // onto a gateway that could not take the turn.
        //
        // The remedy is to DROP the pointer, which is exactly what
        // `resolveDefaultGateway()` already does to a dangling CUSTOM pointer —
        // the built-in exemption there is the only reason a built-in never got
        // the same treatment. With the key gone, the next resolve reports
        // `.selectionRequired` and the user is asked to pick, UNLESS exactly one
        // gateway can send under the safety gates, in which case it is adopted
        // silently.
        //
        // Dropping rather than re-pointing HERE is what makes this safe to run
        // unattended:
        //
        //   - It never has to choose a replacement, so it never consults the
        //     send-ability predicate, which fails CLOSED on an unreadable
        //     Keychain. Picking a replacement at this instant would let one
        //     locked-device moment consume the transition and leave the pointer
        //     dangling permanently, since nothing re-detects it afterwards.
        //   - The bootstrap is lazy and idempotent: while secrets are unreadable
        //     it adopts nothing and persists nothing, so the very next read after
        //     unlock settles it. Self-healing instead of one-shot.
        //   - It inherits the bootstrap's answer rather than inventing a second
        //     one, so a peer's Forget lands on the same gateway a LOCAL Forget of
        //     the same built-in would have picked (`SettingsViewModel
        //     .clearRemoteAgent` promotes any surviving configured gateway,
        //     customs included — Decision B). Same action, same outcome, whichever
        //     device it happened on.
        //
        // This does NOT fight `deleteCustomGateway`'s park-on-a-built-in rule: the
        // park leaves a pointer with no definition to lose, so it can never
        // produce the present-before/absent-after transition below. Only a real
        // deletion can.
        //
        // The active-conversation pointer goes with it: the thread it names is
        // bound to a gateway that no longer exists, and if that built-in is later
        // set up against a DIFFERENT server, a surviving pointer could silently
        // continue the old thread there.
        if case .serverChange = change.reason,
           let ref = defaultBuiltInWasDefined,
           !hasSyncedRemoteAgentDefinition(ref) {
            // Settle the legacy device-local migration FIRST, while the pointer it
            // reads is still here. It takes its local-wins arm and marks itself
            // done, which is the correct and cheapest outcome available at this
            // instant.
            //
            // A hand-back of the dead built-in is impossible from either side, so
            // this is not the safety it once looked like: the seed inherits the
            // legacy KVS value ONLY when the gateway it names can send, and a
            // gateway whose definition has just vanished cannot. Placed here
            // rather than in the capture above so it stays behind the file-server
            // seeding step, whose ordering is pinned by its own doc.
            ensureDefaultBackendDeviceLocalMigrated()
            defaults.removeObject(forKey: Constants.remoteAgentDefaultBackendKVSKey)
            clearActiveConversation()
        }

        // A fresh install's legacy-default seed waits for exactly this: the bulk
        // arrival that makes the fossil's gateway send-able. Deliberately NOT
        // restricted to `.serverChange`, unlike the retires above —
        // `.initialSyncChange` IS the fresh-install download the seed is waiting
        // for. Those blocks exclude it because an initial sync can deliver state
        // OLDER than this device's own setup, which is indistinguishable from a
        // removal — an argument about DELETING. This only ever writes a pointer
        // into an EMPTY slot and can never re-point an existing one (arm 1 wins
        // first), so nothing it does is destructive.
        retryDeferredDefaultSeedIfPending()

        if didChange {
            postSettingsDidChangeRemotely()
        }
    }
}
