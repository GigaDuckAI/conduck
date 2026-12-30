// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Lightweight settings reader for watchOS.
/// Speech preferences use iCloud KVS and the paired phone. Gateway addresses
/// come only from the phone's settings envelopes, persisted locally alongside
/// their auth schemes and pins. KVS syncs independently of Watch credentials.
@Observable
final class WatchSettingsReader {
    static let shared = WatchSettingsReader()

    private let kvs: any UbiquitousStore
    private let secrets: any SecretStore

    /// Watch-local App Group UserDefaults — durable across cold launch. Holds
    /// the cert fingerprint (which iOS keeps per-device, NOT in KVS), so
    /// a cold ControlWidget launch can pin without a live envelope.
    private let appGroupDefaults: any DefaultsStore

    /// External-change feed for the ubiquitous store.
    private let changes: any KVSChangeSource
    private let proAccess: @Sendable () -> ProAccessSnapshot
    private static let knownGatewayRefsKey = "remoteAgent.freeGatewayKnownRefs.v1"
    private static let freeSelectionRequiredKey = "remoteAgent.freeGatewaySelectionRequired.v1"

    init(dependencies: SettingsDependencies = .processDefault,
         proAccess: @escaping @Sendable () -> ProAccessSnapshot = { ProAccess.current }) {
        self.proAccess = proAccess
        self.kvs = dependencies.ubiquitous
        self.secrets = dependencies.secrets
        self.appGroupDefaults = dependencies.defaults
        self.changes = dependencies.changes
        self.offersCoordinator = dependencies.defaults.bool(forKey: CoordinatorVoiceWire.watchAvailabilityFlag)

        loadFromiCloudKVS()
        observeChanges()
    }

    // MARK: - Cached settings

    /// What to offer in the Ask chooser when this Watch also has Pro.
    /// This hint never authorizes delivery, even when the phone is offline.
    private(set) var offersCoordinator: Bool

    /// Active STT preset ID. Updated ONLY via
    /// `updateActiveSTT(presetID:apiKey:timestamp:)` — the WCSession
    /// `applicationContext` path no longer touches this; the envelope is
    /// the only source (WCSession atomicity). Initial value is
    /// the V1 default until the first envelope arrives.
    private(set) var activePresetID: String = Constants.sttActivePresetIDDefault

    /// Preferred transcription language hint (ISO 639-1). Optional — STT provider
    /// auto-detects when nil.
    var preferredLanguage: String?

    /// Active preset's optional custom model override (Feature 1 — Custom STT).
    /// Updated ONLY via `updateActiveSTT(...)` from an `STTBroadcastEnvelope`
    /// (the iPhone is the single source — no separate Watch KVS read, which
    /// would reopen the torn-read race against the atomic envelope). Nil = the
    /// provider's pinned default model. `WatchSTTRequest` reads this so a Gemini
    /// override rewrites the upload URL and a Qwen override changes the body tag.
    /// Mirrored to the Watch App Group so a cold ControlWidget launch (which
    /// rehydrates `activePresetID` from KVS before the first live envelope) can
    /// still resolve the override device-locally.
    private(set) var activeCustomModel: String?

    /// In-memory cache of the active STT preset's API key. Populated when iPhone
    /// broadcasts via WCSession `transferUserInfo`. **NOT persisted here** — the
    /// canonical store is the Watch Keychain owned by `WatchIdentityResolver`
    /// (account = `Constants.sttApiKeyKeychainAccount(for: activePresetID)`).
    /// This property exists as a fast in-memory lookup for hot paths; callers
    /// that need authoritative retrieval (e.g., cold-launch ControlWidget) should
    /// hit `WatchIdentityResolver.getSTTAPIKey(forPresetID:)`.
    ///
    /// Watch caches ONE key — the active provider's only — never a
    /// per-preset dict. iPhone re-broadcasts whenever the active preset
    /// switches.
    var apiKey: String?

    /// Highest monotonic timestamp observed in an STT envelope from iPhone.
    /// `updateActiveSTT(presetID:apiKey:timestamp:)` rejects any envelope
    /// with `timestamp <= lastEnvelopeTimestamp` — defeats out-of-order
    /// queue drains after wake.
    private(set) var lastEnvelopeTimestamp: TimeInterval = 0

    // MARK: - TTS cached state (cloud Text-to-Speech)
    //
    // The active TTS provider + its shared API key + the optional voice override
    // ride the SAME atomic `STTBroadcastEnvelope` as the STT triple, committed
    // under the SAME monotonic-timestamp guard (`updateActiveSTT(...)`), so no
    // reader observes a torn STT/TTS state. The other agent's `WatchReplySpeaker`
    // reads these three properties to fetch cloud TTS on the wrist (falling back
    // to Apple's synthesizer on any failure).

    /// Active TTS provider id (matches `TTSProvider.id`). Defaults to
    /// `Constants.ttsActiveProviderIDDefault` (`apple-tts`) until the first
    /// envelope arrives. Mirrored to the Watch App Group for cold-launch
    /// resolution (parity with `activePresetID`).
    private(set) var activeTTSProviderID: String = Constants.ttsActiveProviderIDDefault

    /// Optional TTS voice override (`tts.voice.<id>`). Nil = the provider's
    /// pinned `defaultVoice`. Mirrored to the Watch App Group for cold launch.
    private(set) var ttsVoice: String?

    /// Optional per-provider TTS MODEL override (`tts.customModel.<id>`). Nil =
    /// the provider's pinned `model`. Rides the SAME atomic envelope as
    /// `ttsVoice`; `WatchReplySpeaker` passes it to `WatchTTSClient.synthesize`
    /// so the wrist sends the override instead of `provider.model`. Mirrored to
    /// the Watch App Group for cold launch.
    private(set) var ttsCustomModel: String?

    /// In-memory cache of the active TTS provider's API key (read from the
    /// vendor's SHARED `stt.apiKey.<…>` slot on the iPhone). **NOT persisted**
    /// here — like the STT `apiKey`, it lives only in memory; nil for keyless
    /// Apple TTS. Privacy invariant: never log or print.
    private(set) var ttsApiKey: String?

    // MARK: - Remote Agent (Personal AI) cached state
    //
    // In-memory cache hydrated by `updateRemoteAgent(...)` when iPhone
    // broadcasts a `RemoteAgentBroadcastEnvelope`. Persistent storage
    // for the bearer token lives in Watch Keychain (via
    // `WatchIdentityResolver.storeRemoteAgentToken(_:for:secrets:)`) so cold-launch
    // ControlWidget paths survive without an iPhone round-trip.

    /// Active Personal AI gateway backend ref (single-envelope mirror), as a
    /// `rawString` ("openclaw" / "hermes" / "custom_<uuid>"). Hydrated at init
    /// from the Watch App Group, then refreshed by the live envelope. The legacy
    /// `remoteAgentBackend` computed accessor (per-ref section below) derives a
    /// `RemoteAgentBackend?` from this for built-in-only readers.
    private(set) var remoteAgentBackendRef: String?

    /// Legacy single-envelope mirror of the gateway base URL.
    private(set) var remoteAgentURL: URL?

    /// Optional pinned SHA-256 fingerprint (lowercase hex) for the gateway's
    /// leaf cert. Nil = default ATS chain validation. Hydrated at init from the
    /// Watch App Group UserDefaults (iOS keeps it per-device, not in KVS;
    /// the Watch persists its own copy when the envelope arrives), so a cold
    /// ControlWidget launch pins correctly without a live envelope.
    private(set) var remoteAgentCertFingerprint: String?

    /// Active conversation session ID
    /// (`docs/ai-context/spec.md`). Nil = no live session. Cross-
    /// device continuity: Watch adopts whatever the iPhone broadcasts so
    /// a conversation started on iPhone can continue on Watch within the
    /// session-continuation policy window.
    private(set) var remoteAgentActiveSession: String?

    /// Highest monotonic timestamp observed in a Personal AI envelope.
    /// `updateRemoteAgent(...)` / `updateRemoteAgents(multi:)` reject any
    /// envelope with `timestamp <= lastRemoteAgentEnvelopeTimestamp` — defeats
    /// out-of-order queue drains after wake. SHARED high-water mark across the
    /// single + multi envelopes so a stale single-envelope drain can't clobber
    /// a fresher multi-envelope and vice versa.
    private(set) var lastRemoteAgentEnvelopeTimestamp: TimeInterval = 0

    // MARK: - Remote Agent — Per-Ref cached state (custom-gateways)
    //
    // Decision D — full multi-gateway Watch support, extended to custom gateways.
    // The Watch receives ALL configured gateways (built-ins + customs) via the
    // `RemoteAgentMultiBroadcastEnvelope` and routes each conversation to ITS
    // bound REF. URL + cert + name + model are cached per ref STRING
    // ("openclaw" / "hermes" / "custom_<uuid>"); the per-ref bearer token lives
    // in Watch Keychain (`WatchIdentityResolver.getRemoteAgentToken(for: String)`).
    //
    // Cold-launch durability: the Watch App Group holds the per-ref URL, cert
    // and hosted model. The custom ROSTER (name/model/badge)
    // is persisted as `[CustomGateway]` JSON under `customGatewaysRegistryKey`
    // in the Watch App Group — this IS the known-customs index used to clear
    // dropped per-ref slots. `remoteAgentDefaultBackendRef` mirrors the iPhone
    // default pointer (KVS + App Group).

    /// Per-ref cached gateway base URLs (keyed by `rawString`). Hydrated by
    /// `updateRemoteAgents(multi:)` and the cold-launch durable-store rehydrate.
    private(set) var remoteAgentURLs: [String: URL] = [:]

    /// Per-ref cached pinned SHA-256 cert fingerprints (lowercase hex).
    /// Absent key = default ATS chain validation for that ref.
    private(set) var remoteAgentCertFingerprints: [String: String] = [:]

    /// The selected model for OpenRouter or a custom gateway, sent with the turn.
    private(set) var remoteAgentModels: [String: String] = [:]

    /// Per-ref cached auth scheme (`.bearer` / `.none`). Absent key resolves to
    /// `.bearer` (fail closed). A `.none` ref is keyless — sendable on URL alone,
    /// no Authorization header. Set ONLY from an explicit envelope `authScheme`,
    /// never inferred from a missing token.
    private(set) var remoteAgentAuthSchemes: [String: RemoteAgentAuthScheme] = [:]

    /// Per-ref cached file-transfer READINESS (the iPhone's
    /// `fileTransferReadySnapshot(for:) != nil` gate, couriered in each
    /// sub-envelope's `fileTransferAvailable`). Absent key = not ready (false).
    /// The wrist can't evaluate readiness itself (the file-server credential
    /// never syncs to it), so this cache IS its only source. Read at converse
    /// time by `WatchAudioUploader.uploadConverse` to decide whether the
    /// (spoken) turn carries the per-turn file-delivery instruction — a capable
    /// device that later opens the thread renders the download chip via the
    /// retroactive output-scan. Rebuilt ATOMICALLY per multi-envelope so a ref
    /// dropped (or gone not-ready) on the iPhone never retains a stale `true`.
    private(set) var remoteAgentFileTransferReadyByRef: [String: Bool] = [:]

    /// Per-ref cached file-lane IDENTITY (the iPhone's
    /// `FileTransferSnapshot.durableLaneID`, couriered in each sub-envelope's
    /// `fileTransferLaneID`). Absent key = no provable lane for this ref.
    ///
    /// This is what makes a Watch turn RECOVERABLE. The wrist stamps the id onto
    /// the agent reply it persists, and the retroactive output scan a capable
    /// device runs on thread-open only revisits rows that carry one — an
    /// unstamped wrist turn is invisible to that scan forever. The wrist itself
    /// never probes, downloads, or renders a chip; it only records provenance.
    ///
    /// Rebuilt ATOMICALLY per multi-envelope (same posture as
    /// `remoteAgentFileTransferReadyByRef`) so a ref that lost its lane on the
    /// iPhone can't retain a stale identity, and CLEARED wholesale when a legacy
    /// single envelope is accepted — provenance fails closed rather than
    /// outliving the multi-gateway sender that vouched for it.
    private(set) var remoteAgentFileLaneIDByRef: [String: String] = [:]

    /// Per-ref cached file-server RETURN capability — whether that gateway's file
    /// server can LIST a collection at all (the iPhone's
    /// `FileTransferSnapshot.returnCapable`, couriered in each sub-envelope's
    /// `fileTransferReturnCapable`).
    ///
    /// ABSENT KEY = CAPABLE, the opposite polarity to every sibling map here, and
    /// deliberately so. The flag is a NARROWING the app applies only on a
    /// structural refusal the server itself stated (a `405`/`501` answer to a
    /// `PROPFIND` of a collection that certainly exists); everything else —
    /// transport failure, timeout, 401, 403, 429, 5xx, redirect — proves nothing.
    /// "No stored value" is therefore absence of evidence, not evidence of
    /// absence, and a `false` default would switch wrist file return off for
    /// every pair mid-upgrade and for every pair whose iPhone predates this
    /// courier. Matches `SettingsManager.getFileServerReturnCapable`, which the
    /// iPhone reads with the same default before broadcasting.
    ///
    /// THE WRIST CANNOT MEASURE THIS ITSELF and must never try: it holds no
    /// file-server credential by design, so it issues no absence witness and has
    /// no way to discover a refusal. This cache is its only source, and it exists
    /// because the wrist still NAMES a per-dispatch output folder — naming a path
    /// needs no credential — which on an upload-only lane invites the agent to
    /// write into a directory nothing can ever list. Read at dispatch through
    /// `remoteAgentFileLane(for:)`.
    ///
    /// Rebuilt ATOMICALLY per multi-envelope, same posture as the two maps above,
    /// so a ref that lost (or repaired) its lane on the iPhone can never retain a
    /// stale verdict — including a stale `false` for a server the user has since
    /// fixed, which would otherwise silently outlive the repair.
    private(set) var remoteAgentFileReturnCapableByRef: [String: Bool] = [:]

    /// The custom-gateway roster received via the multi-envelope and persisted to
    /// the Watch App Group (`customGatewaysRegistryKey`). Source of truth for a
    /// custom's name / model / badge AND the known-customs index for clearing
    /// dropped per-ref slots. Empty for a built-ins-only install.
    private(set) var customGateways: [CustomGateway] = []

    /// Forgotten-gateway badges this Watch has DERIVED, newest first — never
    /// couriered by the iPhone, never in KVS (`RetiredGatewayBadge` carries why).
    /// Hydrated from the App Group at init and rewritten only through
    /// `persistRetiredGatewayBadges`, so it stays `@Observable`-tracked for the
    /// badge surfaces that read it every body pass.
    private(set) var retiredGatewayBadges: [RetiredGatewayBadge] = []

    /// Default ref a freshly-minted (Watch-originated) conversation binds to when
    /// no per-conversation backend is known, as a `rawString`. Hydrated from KVS
    /// / App Group on cold launch, refreshed by the multi-envelope. Falls back to
    /// `Constants.remoteAgentDefaultBackendDefault` (`.openclaw`) when unset.
    private(set) var remoteAgentDefaultBackendRef: String?

    /// Whether `remoteAgentDefaultBackendRef` names a gateway the user CHOSE.
    /// False only when the iPhone reports that it has no stored default at all
    /// and is projecting its compatibility fallback. Defaults to true: that is
    /// both the ordinary answer and what every iPhone build predating the
    /// `defaultBackendChosen` envelope slot means by staying silent.
    private(set) var remoteAgentDefaultBackendChosen: Bool = true

    /// Active Personal AI gateway backend (single-envelope mirror). Kept for the
    /// legacy single-config readers; derived from `remoteAgentBackendRef`.
    var remoteAgentBackend: RemoteAgentBackend? {
        guard let raw = remoteAgentBackendRef,
              case .builtin(let backend)? = RemoteAgentRef(rawString: raw) else { return nil }
        return backend
    }

    /// The default ref a Watch-minted conversation should bind to, as a
    /// `rawString`. Reads the hydrated/broadcast `remoteAgentDefaultBackendRef`,
    /// falling back to the reference gateway default. Mirrors
    /// `SettingsManager.defaultRemoteAgentRef().rawString`.
    var defaultBackendRef: String {
        remoteAgentDefaultBackendRef ?? Constants.remoteAgentDefaultBackendDefault.rawValue
    }

    /// Whether `defaultBackendRef` is a gateway the user chose on their iPhone,
    /// as opposed to the fallback the iPhone projects when nothing is chosen.
    /// A headless capture must REFUSE rather than send when this is false — the
    /// fallback may itself be configured here, and a send would bind the new
    /// conversation to it permanently (I1).
    var hasChosenDefaultBackend: Bool {
        remoteAgentDefaultBackendChosen
    }

    /// All refs currently configured ON THIS WATCH (cached URL + Keychain token
    /// present), built-ins first (`RemoteAgentBackend.allCases` order) then
    /// customs (roster order). Parity with the iOS
    /// `SettingsManager.configuredRemoteAgentRefs()`. Supplies the gateway rows
    /// of the Ask destination chooser, shown on every press.
    func configuredBackendRefs() -> [String] {
        var refs: [String] = RemoteAgentBackend.allCases
            .map(\.rawValue)
            .filter { remoteAgentConfig(for: $0) != nil }
        for gateway in customGateways {
            let ref = gateway.ref.rawString
            if remoteAgentConfig(for: ref) != nil {
                refs.append(ref)
            }
        }
        return refs
    }

    // MARK: - In-app "Ask" pending new-conversation backend hint
    //
    // One-shot, device-local intent set by the in-app "Ask" button before
    // `startRecording()`. `resolveActiveConversationAndBackend()` consumes it
    // FIRST: present → mint a NEW conversation bound to that backend (always-new
    // + gateway choice); absent → existing headless policy fallthrough. Persisted
    // to the Watch App Group (NOT iCloud KVS) because the converse hop can be
    // re-entered in a relaunched process via the background-STT-fallback delegate
    // — an in-memory flag would be lost and the turn would silently fall back to
    // the default gateway (violating the no-silent-reroute invariant). App-Group
    // (not KVS) so this transient intent never syncs to another device.

    /// Set the pending in-app new-conversation ref hint (a `rawString`).
    /// Privacy/routing: device-local only. A custom ref ("custom_<uuid>") must
    /// survive intact, so the value is the raw ref string — NOT enum-filtered.
    func setPendingInAppNewConversationBackend(_ ref: String) {
        appGroupDefaults.set(ref, forKey: Constants.remoteAgentPendingInAppNewConversationBackendKey)
    }

    /// Read THEN remove the pending hint (one-shot). Returns the ref string if a
    /// hint was present, else nil. Removing on read guarantees a single
    /// consumption — a second consume returns nil. No `RemoteAgentRef(rawString:)`
    /// gate here — a "custom_<uuid>" ref must round-trip; the routing caller
    /// validates configuration downstream (nil config → not-configured, no reroute).
    func consumePendingInAppNewConversationBackend() -> String? {
        guard let raw = appGroupDefaults.string(forKey: Constants.remoteAgentPendingInAppNewConversationBackendKey) else {
            return nil
        }
        appGroupDefaults.removeObject(forKey: Constants.remoteAgentPendingInAppNewConversationBackendKey)
        return raw
    }

    /// Read the pending hint WITHOUT consuming it. The relay queue persists the
    /// picked gateway beside the capture so a settlement that lands minutes
    /// later — in a process that never saw the pick — still mints against the
    /// gateway the person chose; reading it there must not steal the one-shot
    /// consumption from the LIVE hop that is still running.
    func peekPendingInAppNewConversationBackend() -> String? {
        appGroupDefaults.string(forKey: Constants.remoteAgentPendingInAppNewConversationBackendKey)
    }

    /// Clear the pending hint without consuming its value. Called on every
    /// reset-to-idle path (cancel / converse-hop error) so a cancelled in-app
    /// Ask can't leave a stale hint for a later headless trigger to consume.
    func clearPendingInAppNewConversationBackend() {
        appGroupDefaults.removeObject(forKey: Constants.remoteAgentPendingInAppNewConversationBackendKey)
    }


    // MARK: - Public API

    /// On activation the latest context may already be available. The
    /// settings pull also carries this display hint, never a dispatch grant.
    func updateCoordinatorOffer(from context: [String: Any]) {
        guard let available = context[CoordinatorVoiceWire.watchAvailabilityFlag] as? Bool,
              available != offersCoordinator else { return }
        appGroupDefaults.set(available, forKey: CoordinatorVoiceWire.watchAvailabilityFlag)
        offersCoordinator = available
    }

    /// Update settings from WCSession application context.
    /// Tolerant decoder — unknown keys ignored, missing keys leave
    /// existing cached value untouched.
    ///
    /// **STT preset is NOT updated here** — the iPhone no longer broadcasts
    /// `sttActivePresetIDKVSKey` via applicationContext (WCSession
    /// atomicity). The envelope path (`updateActiveSTT(...)`) is the only
    /// source for active preset + API key. This method handles
    /// `preferredLanguage` and the "Enable on Watch" master switch (both
    /// non-secret, idempotent).
    func updateFromContext(_ context: [String: Any]) {
        updateCoordinatorOffer(from: context)
        if let lang = context[Constants.sttPreferredLanguageKVSKey] as? String, !lang.isEmpty {
            preferredLanguage = lang
        }
        // "Enable on Watch" master switch — the low-latency copy
        // (`PhoneSessionManager.setWatchEnabled` dual-writes iCloud KVS +
        // applicationContext). Persist to the App-Group mirror (read FIRST by
        // `refreshWatchEnabledCache()`) so a laggy KVS sync can never roll a
        // delivered toggle back, then commit the render-path cache. Latest-
        // value semantics — no timestamp guard (applicationContext is a
        // single latest snapshot).
        if let enabled = context[Constants.watchEnabledKey] as? Bool {
            appGroupDefaults.set(enabled, forKey: Constants.watchEnabledKey)
            watchEnabledCache = enabled
        }
    }

    /// Watch App Group key for the active preset's custom model override.
    /// Device-local (NOT iCloud KVS): the iPhone broadcasts the override inside
    /// the atomic `STTBroadcastEnvelope`, and we persist the accepted value here
    /// only so a cold ControlWidget launch (which rehydrates `activePresetID`
    /// from KVS) resolves the same override before the first live envelope. A
    /// separate KVS read would reopen the torn-read race the envelope closes.
    private static let activeCustomModelKey = "watch.activeCustomModel"

    /// Watch App Group keys for the active TTS provider + voice override
    /// (cold-launch durability). Device-local (NOT iCloud KVS): the iPhone
    /// broadcasts the TTS triple inside the atomic `STTBroadcastEnvelope`, and
    /// we persist the accepted provider/voice here only so a cold ControlWidget
    /// launch resolves the same TTS state before the first live envelope. The
    /// TTS API key stays in-memory only (parity with the STT `apiKey`).
    private static let activeTTSProviderIDKey = "watch.activeTTSProviderID"
    private static let ttsVoiceKey = "watch.ttsVoice"
    private static let ttsCustomModelKey = "watch.ttsCustomModel"

    /// Watch App Group key for the persisted remote-agent monotonic high-water
    /// timestamp. Device-local (NOT iCloud KVS): `lastRemoteAgentEnvelopeTimestamp`
    /// must survive a Watch process restart so an OLD queued `transferUserInfo`
    /// envelope replayed after relaunch can't regress the effective default. The
    /// in-memory property is hydrated from this slot at first read (before any
    /// queued envelope is applied) and re-persisted whenever an envelope is
    /// accepted — the discard guard then compares against the persisted value.
    private static let lastRemoteAgentEnvelopeTimestampKey = "watch.lastRemoteAgentEnvelopeTimestamp"

    /// Watch App Group flag: an accepted TEARDOWN envelope (`clearAll`) has
    /// purged this Watch's gateway state. Suppresses cold hydration, including
    /// legacy default migration, until the phone sends a real gateway again.
    private static let remoteAgentTornDownKey = "watch.remoteAgentTornDown"

    /// **Watch App Group only** (NO KVS) key for a SPECIFIC ref's couriered
    /// file-server RETURN capability — the iPhone's
    /// `FileTransferSnapshot.returnCapable`, delivered in that ref's
    /// `RemoteAgentBroadcastEnvelope.fileTransferReturnCapable`. Format
    /// `fileServer.returnCapable.<suffix>`, the same shape the iPhone uses for
    /// its own copy, so the two sides name one fact one way.
    ///
    /// Exists purely for COLD-LAUNCH durability, exactly like
    /// `Constants.fileServerLaneIDKey`: a ControlWidget-launched wrist process
    /// can dispatch a turn before any envelope arrives, and without this slot
    /// that turn would fall back to the capable default and name a folder on a
    /// server that has already proved it can never list one.
    ///
    /// NOT read from iCloud KVS even though the iPhone dual-writes this key
    /// there. KVS on watchOS is a laggy mirror with no ubiquity token, and the
    /// verdict must stay paired with the READINESS and LANE IDENTITY the same
    /// envelope carried — three facts read from one iPhone-side snapshot. A live
    /// KVS read could hand back a verdict describing a different lane than the
    /// one this dispatch is about to use.
    ///
    /// Internal rather than private so the wrist's own contract tests can seed
    /// and clear the durable slot without duplicating the literal — the sibling
    /// keys live in `Constants`, which is the iPhone target's file.
    static func fileServerReturnCapableKey(for ref: RemoteAgentRef) -> String {
        "fileServer.returnCapable." + ref.storageKeySuffix
    }

    /// Atomic update for { activePresetID, apiKey, activeCustomModel, the TTS
    /// triple, lastEnvelopeTimestamp } triggered by an incoming
    /// `STTBroadcastEnvelope`. Rejects out-of-order envelopes via the monotonic-
    /// timestamp guard (returns `false` if the supplied timestamp is not strictly
    /// greater than the highest seen so far). On accept, updates all fields
    /// together so no caller can observe a torn state (presetID-B + key-A, or
    /// STT-B + TTS-A).
    ///
    /// `customModel` + the TTS args are additive (defaulted nil) so the
    /// pre-Custom-STT / pre-TTS call shapes stay valid; the live
    /// `WatchSessionManager` path threads the envelope's fields through.
    ///
    /// Returns `true` if the envelope was applied; `false` if it was rejected
    /// as stale.
    @discardableResult
    func updateActiveSTT(
        presetID: String,
        apiKey: String?,
        customModel: String? = nil,
        ttsProviderID: String? = nil,
        ttsApiKey: String? = nil,
        ttsVoice: String? = nil,
        ttsCustomModel: String? = nil,
        timestamp: TimeInterval
    ) -> Bool {
        guard timestamp > lastEnvelopeTimestamp else { return false }
        self.activePresetID = presetID
        // `apiKey` is optional — nil means the active
        // provider is keyless (Apple on-device). We clear the cached
        // in-memory key on nil so any post-switch consult observes the
        // correct "no key for this active provider" state.
        self.apiKey = apiKey
        // Feature 1 (Custom STT): apply the per-preset model override inside the
        // same monotonic guard so it's part of the atomic commit. Empty/nil →
        // clear (provider's pinned default applies). Mirror to the Watch App
        // Group for cold-launch durability.
        let normalizedModel = (customModel?.isEmpty == false) ? customModel : nil
        self.activeCustomModel = normalizedModel
        if let normalizedModel {
            appGroupDefaults.set(normalizedModel, forKey: Self.activeCustomModelKey)
        } else {
            appGroupDefaults.removeObject(forKey: Self.activeCustomModelKey)
        }
        // TTS: commit the TTS triple under the SAME monotonic guard. A legacy
        // envelope carries no TTS fields (`ttsProviderID == nil`) — fall back to
        // the default so an un-upgraded iPhone never strands the wrist on a stale
        // cloud TTS provider. API key is in-memory only; provider + voice mirror
        // to the App Group for cold launch.
        let resolvedTTSProviderID = (ttsProviderID?.isEmpty == false)
            ? ttsProviderID!
            : Constants.ttsActiveProviderIDDefault
        self.activeTTSProviderID = resolvedTTSProviderID
        appGroupDefaults.set(resolvedTTSProviderID, forKey: Self.activeTTSProviderIDKey)
        self.ttsApiKey = ttsApiKey
        let normalizedVoice = (ttsVoice?.isEmpty == false) ? ttsVoice : nil
        self.ttsVoice = normalizedVoice
        if let normalizedVoice {
            appGroupDefaults.set(normalizedVoice, forKey: Self.ttsVoiceKey)
        } else {
            appGroupDefaults.removeObject(forKey: Self.ttsVoiceKey)
        }
        // Per-provider TTS MODEL override — committed under the SAME guard
        // (parity with `ttsVoice` / the STT `customModel`). Empty/nil → clear
        // (the provider's pinned `model` applies). Mirror to the App Group for
        // cold-launch durability.
        let normalizedTTSModel = (ttsCustomModel?.isEmpty == false) ? ttsCustomModel : nil
        self.ttsCustomModel = normalizedTTSModel
        if let normalizedTTSModel {
            appGroupDefaults.set(normalizedTTSModel, forKey: Self.ttsCustomModelKey)
        } else {
            appGroupDefaults.removeObject(forKey: Self.ttsCustomModelKey)
        }
        self.lastEnvelopeTimestamp = timestamp
        return true
    }

    /// Keep a missing bearer token in Keychain, but never let a newly named
    /// endpoint inherit it. Only a previous bearer route to the exact same URL
    /// vouches for reuse. Removing the URL also disables the route after restart.
    /// No suspension is allowed between the timestamp check and the final
    /// settings write: an older pull must never overwrite a newer push's token.
    private func installGatewayCredential(
        ref: String, url: URL, scheme: RemoteAgentAuthScheme, token: String?
    ) -> URL? {
        guard let parsed = RemoteAgentRef(rawString: ref), parsed.rawString == ref else { return nil }
        if scheme == .none {
            WatchIdentityResolver.storeRemoteAgentToken(nil, for: ref, secrets: secrets)
            return url
        }
        let sameDestination = remoteAgentURLs[ref]?.absoluteString == url.absoluteString
            && remoteAgentAuthSchemes[ref] == .bearer
        guard let token, !token.isEmpty else { return sameDestination ? url : nil }
        if !sameDestination {
            // Retire the old destination before replacing its credential.
            appGroupDefaults.removeObject(forKey: Constants.remoteAgentURLKey(for: parsed))
        }
        guard WatchIdentityResolver.storeRemoteAgentToken(token, for: ref, secrets: secrets) else {
            WatchLog.error(.session, "gateway.credential.writeFailed")
            return nil
        }
        return url
    }

    /// Legacy single-gateway sender. Reject stale envelopes before changing
    /// either the legacy Keychain slot or the per-ref route used by dispatch.
    @discardableResult
    func updateRemoteAgent(
        backend: RemoteAgentBackend,
        url: URL,
        fingerprint: String?,
        authScheme: RemoteAgentAuthScheme = .bearer,
        model: String? = nil,
        token: String? = nil,
        sessionID: String?,
        timestamp: TimeInterval
    ) -> Bool {
        guard timestamp > lastRemoteAgentEnvelopeTimestamp else { return false }
        let ref = RemoteAgentRef.builtin(backend).rawString
        let route = installGatewayCredential(ref: ref, url: url, scheme: authScheme, token: token)
        if ref == defaultBackendRef, remoteAgentURLs[ref] != route {
            clearActiveConversation()
        }
        if authScheme == .none {
            WatchIdentityResolver.storeRemoteAgentToken(nil, secrets: secrets)
        } else if route != nil, let token, !token.isEmpty {
            WatchIdentityResolver.storeRemoteAgentToken(token, secrets: secrets)
        }
        self.remoteAgentBackendRef = ref
        self.remoteAgentURL = route
        self.remoteAgentCertFingerprint = fingerprint
        self.remoteAgentActiveSession = sessionID
        self.lastRemoteAgentEnvelopeTimestamp = timestamp
        // Persist the accepted high-water so a relaunch rejects an OLD queued
        // envelope replay (the discard guard above compares against this value).
        appGroupDefaults.set(timestamp, forKey: Self.lastRemoteAgentEnvelopeTimestampKey)

        // Cold-launch durability: persist url + backend + fingerprint to the
        // Watch App Group UserDefaults so a fresh ControlWidget process resolves
        // the gateway with no live envelope.
        appGroupDefaults.set(backend.rawValue, forKey: Constants.remoteAgentBackendKey)
        appGroupDefaults.set(route?.absoluteString, forKey: Constants.remoteAgentURLKey)
        appGroupDefaults.removeObject(forKey: Self.remoteAgentTornDownKey)
        if let fingerprint, !fingerprint.isEmpty {
            appGroupDefaults.set(fingerprint, forKey: Constants.remoteAgentCertFingerprintKey)
        } else {
            appGroupDefaults.removeObject(forKey: Constants.remoteAgentCertFingerprintKey)
        }

        // Also seed the PER-REF caches + App-Group slots for this single
        // backend so multi-aware routing (`remoteAgentConfig(for:)`) resolves it
        // even on a legacy-iPhone (single-envelope) install. The single envelope
        // is built-in-only (an un-upgraded iPhone has no customs), so this only
        // ever seeds a built-in ref.
        remoteAgentURLs[ref] = route
        appGroupDefaults.set(route?.absoluteString, forKey: Constants.remoteAgentURLKey(for: backend))
        remoteAgentModels[ref] = model
        appGroupDefaults.set(model, forKey: Constants.remoteAgentModelKey(for: .builtin(backend)))
        if let fingerprint, !fingerprint.isEmpty {
            remoteAgentCertFingerprints[ref] = fingerprint
            appGroupDefaults.set(fingerprint, forKey: Constants.remoteAgentCertFingerprintKey(for: backend))
        } else {
            remoteAgentCertFingerprints[ref] = nil
            appGroupDefaults.removeObject(forKey: Constants.remoteAgentCertFingerprintKey(for: backend))
        }
        // Seed the per-ref auth scheme too (symmetry with the multi path) so a
        // legacy single-envelope `.none` resolves keyless on the wrist rather than
        // reading the fail-closed `.bearer` default + nil token → not-sendable.
        remoteAgentAuthSchemes[ref] = authScheme
        appGroupDefaults.set(authScheme.rawValue, forKey: Constants.remoteAgentAuthSchemeKey(for: backend))
        // PROVENANCE FAILS CLOSED. A single envelope is what a pre-multi iPhone
        // sends, and it can neither vouch for a file lane nor say that a lane
        // went away. Any cached lane identity was couriered by a DIFFERENT
        // (multi-gateway) sender, so accepting this envelope must retire it —
        // otherwise the wrist would keep stamping turns with a lane whose
        // current sender has no idea it exists. Readiness keeps its existing
        // legacy posture (this path never wrote it either way); only the
        // identity, which is the thing that authorizes a later probe, is dropped.
        // A missing lane costs a chip; a wrong lane costs trust.
        remoteAgentFileLaneIDByRef = [:]
        // The RETURN verdict retires on the same terms and in the same breath.
        // It was couriered by that same multi-gateway sender, and a verdict is a
        // fact about a server this sender cannot even name — so keeping it would
        // leave a `false` orphaned against a gateway nobody currently vouches
        // for. Dropping it resolves to the CAPABLE default, which is the right
        // answer for a legacy sender: an unstated capability is not a proven
        // incapability. It costs nothing here in practice — the lane identity
        // just went with it, and a dispatch with no identity names no folder
        // regardless — but the two must never be able to drift apart.
        remoteAgentFileReturnCapableByRef = [:]
        for builtin in RemoteAgentBackend.allCases {
            appGroupDefaults.removeObject(forKey: Constants.fileServerLaneIDKey(for: .builtin(builtin)))
            appGroupDefaults.removeObject(forKey: Self.fileServerReturnCapableKey(for: .builtin(builtin)))
        }
        for gateway in customGateways {
            appGroupDefaults.removeObject(forKey: Constants.fileServerLaneIDKey(for: gateway.ref))
            appGroupDefaults.removeObject(forKey: Self.fileServerReturnCapableKey(for: gateway.ref))
        }
        // The single envelope carries no default pointer; treat its backend as
        // the default for a legacy install (matches the iPhone single-gateway
        // world where the only configured backend IS the default).
        if remoteAgentDefaultBackendRef == nil {
            remoteAgentDefaultBackendRef = ref
            appGroupDefaults.set(ref, forKey: Constants.remoteAgentDefaultBackendKVSKey)
        }
        return true
    }

    /// Full multi-gateway Watch support. Atomic update
    /// from an incoming `RemoteAgentMultiBroadcastEnvelope`: store EVERY
    /// configured backend's URL + cert (in-memory per-backend caches + App-Group
    /// persistence per backend, mirroring the single-field persistence) plus the
    /// default-backend pointer. Rejects out-of-order envelopes via the SHARED
    /// monotonic high-water mark (returns `false` if `timestamp` is not strictly
    /// greater than the highest seen so far across single + multi envelopes).
    ///
    /// A failed credential write disables only its own route. The remaining
    /// gateways and the new high-water mark are still applied.
    @discardableResult
    func updateRemoteAgents(multi envelope: RemoteAgentMultiBroadcastEnvelope) -> Bool {
        guard envelope.timestamp > lastRemoteAgentEnvelopeTimestamp else { return false }
        // Access metadata never purges a URL or token. A new-format inventory
        // with no choice explicitly means no reviewed selection yet.
        if let known = envelope.knownGatewayRefs {
            appGroupDefaults.set(known, forKey: Self.knownGatewayRefsKey)
            if let selection = envelope.freeGatewaySelection, let data = try? JSONEncoder().encode(selection) {
                appGroupDefaults.set(data, forKey: GatewayFreeSelection.storageKey)
            } else { appGroupDefaults.removeObject(forKey: GatewayFreeSelection.storageKey) }
        }
        if let required = envelope.requiresFreeGatewaySelection {
            appGroupDefaults.set(required, forKey: Self.freeSelectionRequiredKey)
        }

        // EXPLICIT teardown — the user forgot their last gateway on the iPhone.
        // Read from the dedicated flag, never inferred from `backends.isEmpty`,
        // because the decoder drops malformed sub-dicts and an unparseable
        // future schema would otherwise read as "destroy everything".
        let isTeardown = envelope.clearAll == true
        if isTeardown {
            // Only explicit teardown authorizes erasing omitted built-in
            // credentials. A nameless custom can exist outside the roster.
            let refs = Set(RemoteAgentBackend.allCases.map(\.rawValue))
                .union(remoteAgentURLs.keys).union(customGateways.map(\.ref.rawString))
            for ref in refs {
                WatchIdentityResolver.storeRemoteAgentToken(nil, for: ref, secrets: secrets)
            }
            WatchIdentityResolver.storeRemoteAgentToken(nil, secrets: secrets)
        }

        // Rebuild the per-ref caches from this envelope (authoritative snapshot of
        // "all configured refs"). A ref dropped from the configured set on iPhone
        // disappears from these caches + its App-Group slots, so a Watch route to
        // a now-unconfigured ref resolves nil. The custom display fields (name /
        // model / colorID / monogram) ride each sub-envelope and rebuild the
        // local roster below.
        var newURLs: [String: URL] = [:]
        var newCerts: [String: String] = [:]
        var newModels: [String: String] = [:]
        var newAuthSchemes: [String: RemoteAgentAuthScheme] = [:]
        var newFileTransferReady: [String: Bool] = [:]
        var newFileLaneIDs: [String: String] = [:]
        var newFileReturnCapable: [String: Bool] = [:]
        var newCustoms: [CustomGateway] = []
        for sub in envelope.backends {
            let ref = sub.backendRef
            newURLs[ref] = installGatewayCredential(
                ref: ref, url: sub.url, scheme: sub.authScheme, token: sub.token
            )
            // Per-ref file-transfer readiness (the iPhone's ready-gate value).
            // Only the refs in THIS envelope populate the map, so a ref dropped
            // (or gone not-ready) on the iPhone is absent below → false; the
            // atomic reassignment of `remoteAgentFileTransferReadyByRef` at the
            // end drops any stale `true` for an omitted ref.
            newFileTransferReady[ref] = sub.fileTransferAvailable
            // Per-ref lane IDENTITY, stored ONLY alongside a ready lane. The
            // iPhone derives both from one snapshot read, so a lane id without
            // readiness means the pair was torn by an interleaved settings edit;
            // dropping the id in that case keeps "instruction sent" and "turn
            // stamped" describing the same lane. The envelope decoder already
            // rejected anything not in canonical digest shape.
            if sub.fileTransferAvailable, let laneID = sub.fileTransferLaneID {
                newFileLaneIDs[ref] = laneID
            }
            // Per-ref RETURN capability. Recorded for EVERY ref in the envelope,
            // ready or not, and unconditionally — unlike the lane identity above,
            // which is withheld without readiness. The two are asymmetric on
            // purpose: an identity authorizes a later probe, so it must never
            // outlive the readiness it was paired with, whereas this is a plain
            // fact about the server that stays true whether or not the lane is
            // ready right now. The wire key is always encoded and decodes to
            // `true` when missing, so an un-upgraded iPhone lands the capable
            // default here rather than silently disabling wrist file return.
            newFileReturnCapable[ref] = sub.fileTransferReturnCapable
            if let fp = sub.certFingerprintHex, !fp.isEmpty {
                newCerts[ref] = fp
            }
            if let model = sub.model, !model.isEmpty {
                newModels[ref] = model
            }
            // EXPLICIT auth scheme (default `.bearer` on the wire) — keyless is
            // honored only via this field, never inferred from a missing token.
            newAuthSchemes[ref] = sub.authScheme
            // Reconstruct the roster entry for a custom sub-envelope (built-ins
            // carry nil name and are skipped). The name is REQUIRED for a custom
            // (the iPhone builder always sets it); a nameless custom sub is
            // treated as malformed and dropped from the roster (its config still
            // routes via the per-ref slots, but it can't badge/label).
            if case .custom(let id)? = RemoteAgentRef(rawString: ref), let name = sub.name {
                newCustoms.append(CustomGateway(
                    id: id,
                    name: name,
                    model: sub.model,
                    colorID: sub.colorID,
                    monogram: sub.monogram
                ))
            }
        }

        // Known-customs reconciliation: clear App-Group URL/cert slots + Watch
        // Keychain token for any custom ref in the OLD roster that is ABSENT from
        // the NEW envelope (the user deleted that gateway on iPhone). Built-ins
        // are enumerable via `allCases` below; customs are not, so the persisted
        // roster is the only index of which custom slots might linger.
        let newCustomRefs = Set(newCustoms.map { $0.ref.rawString })
        for oldGateway in customGateways {
            let ref = oldGateway.ref.rawString
            guard !newCustomRefs.contains(ref) else { continue }
            appGroupDefaults.removeObject(forKey: Constants.remoteAgentURLKey(for: oldGateway.ref))
            appGroupDefaults.removeObject(forKey: Constants.remoteAgentCertFingerprintKey(for: oldGateway.ref))
            appGroupDefaults.removeObject(forKey: Constants.remoteAgentAuthSchemeKey(for: oldGateway.ref))
            appGroupDefaults.removeObject(forKey: Constants.fileTransferAvailableKey(for: oldGateway.ref))
            appGroupDefaults.removeObject(forKey: Constants.fileServerLaneIDKey(for: oldGateway.ref))
            // The return verdict goes with the gateway it described. A forgotten
            // custom can be re-added later under a NEW uuid, but the suffix here
            // is the OLD one — leaving the slot behind would strand a verdict
            // pointing at a gateway that no longer exists.
            appGroupDefaults.removeObject(forKey: Self.fileServerReturnCapableKey(for: oldGateway.ref))
            if !isTeardown {
                WatchIdentityResolver.storeRemoteAgentToken(nil, for: ref, secrets: secrets)
            }
            // Freeze this gateway's badge before its roster entry goes. This
            // loop IS the wrist's view of "the user forgot a custom on the
            // iPhone", so it is also where the wrist derives the tombstone —
            // the iPhone never ships one. Conversations bound to the gateway
            // sync here via CloudKit and would otherwise lose their colour tag.
            retireGatewayBadge(from: oldGateway)
        }
        // …and drop any record whose gateway the envelope names again, so a
        // retirement derived from a roster that only looked shrunken releases
        // its retention slot.
        pruneRetiredBadges(liveIDs: Set(newCustoms.map(\.id)))

        // Persist per-BUILT-IN url + cert to the Watch App Group (cold-launch
        // durability). Walk ALL built-in cases so a built-in removed from
        // `envelope.backends` has its stale App-Group slots cleared too.
        for backend in RemoteAgentBackend.allCases {
            let ref = RemoteAgentRef.builtin(backend).rawString
            appGroupDefaults.set(newModels[ref], forKey: Constants.remoteAgentModelKey(for: .builtin(backend)))
            if let url = newURLs[ref] {
                appGroupDefaults.set(url.absoluteString, forKey: Constants.remoteAgentURLKey(for: backend))
            } else {
                appGroupDefaults.removeObject(forKey: Constants.remoteAgentURLKey(for: backend))
            }
            if let fp = newCerts[ref] {
                appGroupDefaults.set(fp, forKey: Constants.remoteAgentCertFingerprintKey(for: backend))
            } else {
                appGroupDefaults.removeObject(forKey: Constants.remoteAgentCertFingerprintKey(for: backend))
            }
            if let scheme = newAuthSchemes[ref] {
                appGroupDefaults.set(scheme.rawValue, forKey: Constants.remoteAgentAuthSchemeKey(for: backend))
            } else {
                appGroupDefaults.removeObject(forKey: Constants.remoteAgentAuthSchemeKey(for: backend))
            }
            // Per-ref readiness (cold-launch durability, same App-Group key
            // family the iPhone uses; on the wrist it is written ONLY from the
            // envelope, never locally). Present → write; absent → clear the
            // stale slot so a removed / no-longer-ready built-in doesn't
            // resurrect `true` on the next cold hydrate.
            if let ready = newFileTransferReady[ref] {
                appGroupDefaults.set(ready, forKey: Constants.fileTransferAvailableKey(for: .builtin(backend)))
            } else {
                appGroupDefaults.removeObject(forKey: Constants.fileTransferAvailableKey(for: .builtin(backend)))
            }
            // Lane identity rides the same present-write / absent-clear rule as
            // readiness above, so a ref that lost its lane on the iPhone can't
            // resurrect a stale identity on the next cold hydrate.
            if let laneID = newFileLaneIDs[ref] {
                appGroupDefaults.set(laneID, forKey: Constants.fileServerLaneIDKey(for: .builtin(backend)))
            } else {
                appGroupDefaults.removeObject(forKey: Constants.fileServerLaneIDKey(for: .builtin(backend)))
            }
            // Return capability, same present-write / absent-clear rule. Clearing
            // is what lets a REPAIRED server heal without a wrist relaunch quirk:
            // the slot reads capable again the moment the iPhone stops sending a
            // `false`, and a built-in dropped from the configured set leaves no
            // verdict behind to resurrect on the next cold hydrate.
            if let capable = newFileReturnCapable[ref] {
                appGroupDefaults.set(capable, forKey: Self.fileServerReturnCapableKey(for: .builtin(backend)))
            } else {
                appGroupDefaults.removeObject(forKey: Self.fileServerReturnCapableKey(for: .builtin(backend)))
            }
        }

        // Persist per-CUSTOM url + cert to the Watch App Group (cold-launch
        // durability). Customs present in the new envelope write their slots; the
        // dropped ones were cleared in the reconciliation loop above.
        for gateway in newCustoms {
            let ref = gateway.ref.rawString
            appGroupDefaults.set(newURLs[ref]?.absoluteString, forKey: Constants.remoteAgentURLKey(for: gateway.ref))
            if let fp = newCerts[ref] {
                appGroupDefaults.set(fp, forKey: Constants.remoteAgentCertFingerprintKey(for: gateway.ref))
            } else {
                appGroupDefaults.removeObject(forKey: Constants.remoteAgentCertFingerprintKey(for: gateway.ref))
            }
            if let scheme = newAuthSchemes[ref] {
                appGroupDefaults.set(scheme.rawValue, forKey: Constants.remoteAgentAuthSchemeKey(for: gateway.ref))
            } else {
                appGroupDefaults.removeObject(forKey: Constants.remoteAgentAuthSchemeKey(for: gateway.ref))
            }
            if let ready = newFileTransferReady[ref] {
                appGroupDefaults.set(ready, forKey: Constants.fileTransferAvailableKey(for: gateway.ref))
            } else {
                appGroupDefaults.removeObject(forKey: Constants.fileTransferAvailableKey(for: gateway.ref))
            }
            if let laneID = newFileLaneIDs[ref] {
                appGroupDefaults.set(laneID, forKey: Constants.fileServerLaneIDKey(for: gateway.ref))
            } else {
                appGroupDefaults.removeObject(forKey: Constants.fileServerLaneIDKey(for: gateway.ref))
            }
            if let capable = newFileReturnCapable[ref] {
                appGroupDefaults.set(capable, forKey: Self.fileServerReturnCapableKey(for: gateway.ref))
            } else {
                appGroupDefaults.removeObject(forKey: Self.fileServerReturnCapableKey(for: gateway.ref))
            }
        }

        // Persist the custom roster (App Group JSON) — the known-customs index for
        // the next reconciliation + the cold-launch source for badge/label.
        persistCustomGatewaysToAppGroup(newCustoms)

        let previousDefaultURL = remoteAgentURLs[defaultBackendRef]
        remoteAgentURLs = newURLs
        remoteAgentCertFingerprints = newCerts
        remoteAgentModels = newModels
        remoteAgentAuthSchemes = newAuthSchemes
        // ATOMIC replacement — a ref omitted from this envelope (deleted or gone
        // not-ready on the iPhone) drops out of the map entirely, so
        // `remoteAgentFileTransferReady(for:)` returns false for it rather than
        // retaining a stale `true`.
        remoteAgentFileTransferReadyByRef = newFileTransferReady
        // ATOMIC replacement, same reason as readiness: a ref omitted from this
        // envelope must lose its lane identity entirely rather than let a wrist
        // turn be stamped with a lane the iPhone no longer has.
        remoteAgentFileLaneIDByRef = newFileLaneIDs
        // ATOMIC replacement, third of three. A ref omitted from this envelope
        // loses its verdict entirely (→ the capable default), and a ref whose
        // server was REPAIRED loses its `false` the moment the iPhone re-measures
        // — the wrist must never be the last holder of a stale incapability.
        remoteAgentFileReturnCapableByRef = newFileReturnCapable
        customGateways = newCustoms

        // Effective-default change → clear this Watch's OWN active-conversation
        // pointer (mirrors the iPhone `setDefaultRemoteAgentRef` local clear): the
        // envelope's `defaultBackendRef` is the WATCH-EFFECTIVE default (iPhone
        // already folds in any Watch-specific override). When it DIFFERS from the
        // currently-stored ref, the next headless capture must mint a FRESH thread
        // on the new default instead of reviving the old thread on its prior bound
        // gateway within the continuation TTL (defeats an A→B→A-within-TTL revival).
        // Compared against the stored value BEFORE overwriting so a same-value
        // re-delivery never clears (no spurious thread reset). The pointer is the
        // Watch's own per-device App-Group state, disjoint from the iPhone's.
        let oldDefaultRef = remoteAgentDefaultBackendRef
        remoteAgentDefaultBackendRef = envelope.defaultBackendRef
        appGroupDefaults.set(envelope.defaultBackendRef, forKey: Constants.remoteAgentDefaultBackendKVSKey)
        // A missing slot means CHOSEN — an iPhone that predates the flag never
        // sends it, and reading its silence as "unchosen" would refuse every
        // headless capture on a perfectly configured pair.
        let chosen = envelope.defaultBackendChosen ?? true
        remoteAgentDefaultBackendChosen = chosen
        appGroupDefaults.set(chosen, forKey: Constants.remoteAgentDefaultBackendChosenKey)
        // A reused ref can now name a different server. Losing or regaining
        // the default URL also breaks continuity, even if the ref never changed.
        // A teardown clears unconditionally, including after a prior omission.
        if isTeardown || oldDefaultRef != envelope.defaultBackendRef
            || previousDefaultURL != newURLs[envelope.defaultBackendRef] {
            clearActiveConversation()
        }

        // Cache the Watch-effective session-continuation policy (iPhone's
        // override or its own per-device value) into this Watch's App Group,
        // read FIRST by `sessionContinuationPolicy()`. Replaces the old live-KVS
        // courier. Validate the raw value before persisting (forward-compat: an
        // unknown raw is ignored, leaving the prior cached value intact). A
        // nil `sessionPolicy` (old iPhone) leaves the cache untouched.
        if let rawPolicy = envelope.sessionPolicy,
           SessionContinuationPolicy(rawValue: rawPolicy) != nil {
            appGroupDefaults.set(rawPolicy, forKey: Constants.sessionContinuationPolicyKey)
        }

        // Adopt the activeSessionID from the default ref's sub-envelope (the
        // session pointer is global, Decision A — every sub-envelope carries the
        // same value; read the default's, falling back to any present).
        let defaultSub = envelope.backends.first { $0.backendRef == envelope.defaultBackendRef }
        remoteAgentActiveSession = (defaultSub ?? envelope.backends.first)?.activeSessionID

        // Keep the single-envelope mirror fields coherent for any legacy reader
        // (points at the default ref's config).
        if let dSub = defaultSub ?? envelope.backends.first {
            remoteAgentBackendRef = dSub.backendRef
            remoteAgentURL = newURLs[dSub.backendRef]
            remoteAgentCertFingerprint = dSub.certFingerprintHex
            // Replace any older single-envelope mirror on disk too.
            appGroupDefaults.set(dSub.backendRef, forKey: Constants.remoteAgentBackendKey)
            appGroupDefaults.set(remoteAgentURL?.absoluteString, forKey: Constants.remoteAgentURLKey)
            appGroupDefaults.set(dSub.certFingerprintHex, forKey: Constants.remoteAgentCertFingerprintKey)
        } else if isTeardown {
            // Nothing to point at. Nil the in-memory mirror AND remove its
            // App-Group slots — `hydrateRemoteAgentFromDurableStores` rebuilds
            // these three from those exact keys on a cold launch, so clearing
            // only the properties would let the forgotten gateway's URL walk
            // straight back in at the next relaunch.
            remoteAgentBackendRef = nil
            remoteAgentURL = nil
            remoteAgentCertFingerprint = nil
            appGroupDefaults.removeObject(forKey: Constants.remoteAgentBackendKey)
            appGroupDefaults.removeObject(forKey: Constants.remoteAgentURLKey)
            appGroupDefaults.removeObject(forKey: Constants.remoteAgentCertFingerprintKey)
        }

        // Keep cold hydration disabled after a teardown until a real gateway arrives.
        if isTeardown {
            appGroupDefaults.set(true, forKey: Self.remoteAgentTornDownKey)
        } else if !envelope.backends.isEmpty {
            appGroupDefaults.removeObject(forKey: Self.remoteAgentTornDownKey)
        }

        lastRemoteAgentEnvelopeTimestamp = envelope.timestamp
        // Persist the accepted high-water (parity with the single-envelope path)
        // so a relaunch rejects an OLD queued multi-envelope replay.
        appGroupDefaults.set(envelope.timestamp, forKey: Self.lastRemoteAgentEnvelopeTimestampKey)
        return true
    }

    /// Badge identity for every gateway a wrist row may need to draw: the live
    /// roster plus the forgotten ones. Display surfaces ONLY — routing, the Ask
    /// chooser and the known-customs reconciliation index keep reading
    /// `customGateways`, so a forgotten gateway can never become a send target.
    ///
    /// Composes two `@Observable`-tracked stored properties, so a row's `body`
    /// re-renders when either changes and pays no decode to read them.
    /// `retiredGatewayBadges` is deliberately STORED rather than computed off
    /// `appGroupDefaults`: a per-access `UserDefaults` read plus a JSON decode
    /// would run several times per badge, per row, per body pass on the slowest
    /// device in the fleet, and SwiftUI cannot observe a defaults read at all —
    /// so a write not accompanied by a roster change would leave stale monograms
    /// on screen with nothing to invalidate them.
    var gatewayBadgeRoster: [CustomGateway] {
        customGateways.unioningRetired(retiredGatewayBadges)
    }

    /// Retain a departing custom's local display identity. The shared record
    /// can preserve a name even when no initials can be drawn.
    private func retireGatewayBadge(from gateway: CustomGateway) {
        guard let badge = RetiredGatewayBadge.freeze(gateway, at: Date()),
              let updated = retiredGatewayBadges.retiring(badge)
        else { return }
        persistRetiredGatewayBadges(updated)
    }

    /// Drop records for gateways that are live again — the wrist's copy of the
    /// iPhone's prune, for the same reason: a record derived from a roster that
    /// merely looked shrunken must not hold a retention slot for the life of the
    /// install.
    private func pruneRetiredBadges(liveIDs: Set<UUID>) {
        let pruned = retiredGatewayBadges.pruning(liveIDs: liveIDs)
        guard pruned.count != retiredGatewayBadges.count else { return }
        persistRetiredGatewayBadges(pruned)
    }

    private func persistRetiredGatewayBadges(_ list: [RetiredGatewayBadge]) {
        retiredGatewayBadges = list
        if let data = try? JSONEncoder().encode(list) {
            appGroupDefaults.set(data, forKey: Constants.retiredGatewayBadgesKey)
        }
    }

    /// Persist the received custom-gateway roster to the Watch App Group under
    /// `customGatewaysRegistryKey` (the iPhone uses the SAME key in its own App
    /// Group). This is BOTH the cold-launch source for a custom's name / model /
    /// badge AND the known-customs index used by the next `updateRemoteAgents`
    /// to clear dropped per-ref slots. NEVER written to KVS (the roster carries
    /// no secrets, but mirroring the iPhone App-Group-first posture keeps the
    /// Watch coherent without a sync round-trip).
    private func persistCustomGatewaysToAppGroup(_ list: [CustomGateway]) {
        if list.isEmpty {
            appGroupDefaults.removeObject(forKey: Constants.customGatewaysRegistryKey)
        } else if let data = try? JSONEncoder().encode(list) {
            appGroupDefaults.set(data, forKey: Constants.customGatewaysRegistryKey)
        }
    }

    // THE WATCH COMPILES THE CANONICAL POLICY. `EndpointURLPolicy.swift` and
    // `LocalNetworkHost.swift` are members of this target through the project's
    // membership-exception list, the same way `RemoteAgentClient`,
    // `RemoteAgentTrustEvaluator` and `RemoteAgentFailureContext` are. Both are
    // pure Foundation and isolation-free, which is what makes sharing them safe.
    //
    // A hand-copied twin is not an option, because admissibility turns on a
    // byte-exact address classifier (`inet_aton`/`inet_pton`, IPv4-mapped IPv6,
    // zone ids, the legacy octal grammar) and a second copy of THAT cannot stay
    // in agreement by care. The two MUST agree: a gateway URL reaches this Watch
    // by THREE routes (a multi-gateway WCSession envelope, a legacy single
    // envelope, and cold App-Group hydration) and the phone applies the same
    // rule to the same value — a disagreement is one user being told two
    // different things about one server.
    //
    // The gate lives at `remoteAgentConfig(for:)`, the dispatch chokepoint,
    // because gating one ingest would leave the other two open. Nil-ing the
    // tuple there routes to the existing "not configured" error path, which is
    // exactly what an iPhone on the same build reports for the same value.

    /// Routing resolver. Returns the `(url, token, cert, model)` tuple for
    /// a SPECIFIC ref (a `rawString`), or nil when that ref is not configured on
    /// this Watch (no cached URL OR no Keychain token). The routing caller maps
    /// nil to the existing "not configured" error path (Decision B — no silent
    /// reroute to default). Token is read from the per-ref Watch Keychain slot;
    /// cert from the per-ref cache (nil = ATS default trust); model from the
    /// per-ref model cache.
    func remoteAgentConfig(for ref: String) -> (url: URL, token: String, authScheme: RemoteAgentAuthScheme, cert: String?, model: String?)? {
        guard isRemoteAgentActive(ref) else { return nil }
        guard let url = remoteAgentURLs[ref], EndpointURLPolicy.isAdmissible(url) else { return nil }
        let scheme = remoteAgentAuthSchemes[ref] ?? .bearer
        // Older Watch builds did not persist the selected hosted model. Wait
        // for the phone's next envelope instead of sending a model-less turn.
        if ref == RemoteAgentBackend.openrouter.rawValue {
            guard url.absoluteString == Constants.openRouterBaseURLString, scheme == .bearer,
                  let model = remoteAgentModels[ref],
                  !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        }
        let cert = remoteAgentCertFingerprints[ref]
        // A saved fingerprint over plain `http` is a configuration this build
        // cannot create (both the editor and the pairing parser refuse it), but a
        // version-skewed peer can sync one in. FAIL CLOSED rather than connect
        // with the pin silently dropped: honouring the address would leave the
        // user believing a protection is in force that never runs, and the phone
        // applies the identical fence in `SettingsManager.remoteAgentSnapshot`
        // — the wrist and the phone must not tell one user two stories about one
        // server.
        if cert != nil, EndpointURLPolicy.pinCannotApply(to: url) { return nil }
        let storedToken = WatchIdentityResolver.getRemoteAgentToken(for: ref, secrets: secrets)
        // `.bearer` requires a non-empty token (fail closed — keyless is NEVER
        // inferred from a missing token); `.none` (keyless) routes on URL alone.
        if scheme.requiresToken, (storedToken?.isEmpty ?? true) {
            return nil
        }
        return (url, storedToken ?? "", scheme, cert, remoteAgentModels[ref])
    }

    /// Opening a task directly must not bypass the destination check in
    /// Ask Coordinator. A gateway slot may have been reused since the task
    /// was created. Only the exact original destination may see that history.
    func directConfig(for row: ConversationRecord)
        -> (url: URL, token: String, authScheme: RemoteAgentAuthScheme, cert: String?, model: String?)? {
        guard let config = remoteAgentConfig(for: row.backend) else { return nil }
        if row.coordinatorID == nil && row.coordinatorSeal == nil { return config }
        guard row.coordinatorID != nil, row.projectID == nil, let seal = row.coordinatorSeal,
              let destination = CoordinatorVoiceOption.stamp(
                ref: row.backend, url: config.url, token: config.token, authScheme: config.authScheme,
                model: config.model, cert: config.cert
              ), CoordinatorTasks.seal(id: row.id, destination: destination) == seal else { return nil }
        return config
    }

    /// A phone consultation is never an entitlement or a source of credentials.
    /// Resolve the reviewed destination against this wrist's current settings
    /// before creating a thread, and again after any asynchronous preparation.
    func coordinatorConfig(for recipient: CoordinatorVoiceOption)
        -> (url: URL, token: String, authScheme: RemoteAgentAuthScheme, cert: String?, model: String?)? {
        guard isWatchEnabled(), proAccess().hasProAccess,
              let config = remoteAgentConfig(for: recipient.ref),
              recipient.matches(ref: recipient.ref, url: config.url, token: config.token,
                                authScheme: config.authScheme, model: config.model, cert: config.cert)
        else { return nil }
        return config
    }

    /// The phone's inventory includes saved connections that cannot currently
    /// supply a credential. They count toward the allowance on both devices.
    private var savedGatewayRefs: Set<RemoteAgentRef> {
        let known = appGroupDefaults.stringArray(forKey: Self.knownGatewayRefsKey) ?? Array(remoteAgentURLs.keys)
        return Set(known.compactMap(RemoteAgentRef.init(rawString:)).filter { $0 != .builtin(.openrouter) })
    }

    var exceedsFreeGatewayAllowance: Bool { savedGatewayRefs.count > Constants.maxConfiguredGateways }

    /// Re-evaluated for every dispatch, including a bound conversation or a
    /// cold headless capture. The phone can narrow access but never grant Pro;
    /// verified StoreKit access on this device is the only unlimited grant.
    func isRemoteAgentActive(_ rawRef: String) -> Bool {
        guard let ref = RemoteAgentRef(rawString: rawRef) else { return false }
        let access = proAccess()
        if ref == .builtin(.openrouter) || access.hasProAccess { return true }
        let expired = access.hasExpiredSubscription || appGroupDefaults.bool(forKey: Self.freeSelectionRequiredKey)
        let selection = appGroupDefaults.data(forKey: GatewayFreeSelection.storageKey).flatMap {
            try? JSONDecoder().decode(GatewayFreeSelection.self, from: $0)
        }
        return GatewayActivationState.resolve(savedRefs: savedGatewayRefs, selection: selection,
            access: ProAccessSnapshot(hasProAccess: false, hasExpiredSubscription: expired)).permits(ref)
    }

    /// Whether the gateway bound to `ref` (a `rawString`) has a READY file lane,
    /// per the iPhone-couriered per-ref cache. Absent key → false (a ref never
    /// broadcast, or one whose readiness was dropped and REPLACED out of the map
    /// by a newer multi-envelope). The Watch converse dispatch reads this to
    /// gate the per-turn file-delivery instruction on its spoken turns.
    func remoteAgentFileTransferReady(for ref: String) -> Bool {
        remoteAgentFileTransferReadyByRef[ref] ?? false
    }

    /// Whether the gateway bound to `ref` (a `rawString`) has a file server that
    /// can LIST a collection, per the iPhone-couriered per-ref cache. Absent key
    /// → TRUE (see `remoteAgentFileReturnCapableByRef` for why the default runs
    /// the other way from every sibling accessor here).
    ///
    /// Deliberately NOT gated on readiness. Readiness is a live property of the
    /// lane; this is a property of the SERVER, and answering "capable" for a
    /// currently-unready lane is honest — the mint gate refuses on readiness
    /// anyway, so folding the two here would only hide which fact did the
    /// refusing.
    func remoteAgentFileReturnCapable(for ref: String) -> Bool {
        remoteAgentFileReturnCapableByRef[ref] ?? true
    }

    /// The file-lane facts a converse dispatch needs, resolved TOGETHER: whether
    /// to splice the per-turn file-delivery instruction, the lane identity to
    /// stamp on the reply so a capable device's retroactive output scan can prove
    /// which lane that turn belongs to, and whether that lane's server can list a
    /// folder at all.
    ///
    /// One accessor, not three reads, because the three answers are one decision:
    /// a turn that carries the instruction should carry the identity, an identity
    /// without readiness must never be stamped (it would authorize a later probe
    /// for a turn that never invited a file), and a folder must not be named on a
    /// lane that can never list one. `laneID` is therefore nil whenever `ready`
    /// is false, whatever the caches hold.
    ///
    /// `laneID == nil` with `ready == true` is legitimate and means exactly one
    /// thing: the sender is an iPhone that predates the lane courier. The turn
    /// still asks for the file; it simply can't be scanned later. That is the
    /// old behavior preserved, never a new failure.
    ///
    /// `returnCapable == false` with a READY lane and a real identity is the
    /// upload-only server (plain nginx with `dav_methods PUT DELETE`, say): the
    /// wrist may still send files UP and its earlier uploads stay reachable, so
    /// the identity is handed back in full. WITHHOLDING THE IDENTITY IS NOT A
    /// SUBSTITUTE FOR THE FLAG and must not be tried — `ConversationHistoryAssembler`
    /// reads the same id to recognise a thread's earlier server files as
    /// reachable, and an upload-only lane's earlier uploads genuinely are, so a
    /// withheld id would make every wrist turn claim the user's own attachments
    /// unavailable. Only the folder-minting decision narrows.
    func remoteAgentFileLane(
        for ref: String
    ) -> (ready: Bool, laneID: String?, returnCapable: Bool) {
        let ready = remoteAgentFileTransferReady(for: ref)
        return (
            ready,
            ready ? remoteAgentFileLaneIDByRef[ref] : nil,
            remoteAgentFileReturnCapable(for: ref)
        )
    }

    /// Resolve the pinned cert fingerprint for the gateway bound to `ref` (a
    /// `rawString`). Falls back to the single-config `remoteAgentCertFingerprint`
    /// when `ref` IS the single-envelope mirror's ref (covers a legacy install
    /// whose per-ref cache rebuild hasn't populated yet). Nil = ATS default trust.
    ///
    /// KEYED BY REF, NOT BY HOST, and that is load-bearing. The background
    /// converse `URLSession` is shared across backends, so its per-challenge
    /// trust handler can't capture a single backend's cert — but the task's own
    /// `taskDescription` envelope names the ref it was dispatched for, and that
    /// same ref chose the URL and token (`remoteAgentConfig(for:)`). Matching the
    /// CHALLENGE HOST instead resolved nil for any host no configured ref points
    /// at — i.e. exactly a redirect target — and a background session always
    /// follows redirects, so the pin silently stopped applying on the one hop it
    /// existed to cover. Same host-blind resolution as every sibling background
    /// lane (`RemoteAgentTrustEvaluator.converseTaskPin(for:metadata:)`,
    /// `STTClient+Background`, `BackgroundFileTransfer`).
    func remoteAgentCertFingerprint(forRef ref: String) -> String? {
        if let cert = remoteAgentCertFingerprints[ref], !cert.isEmpty {
            return cert
        }
        // Legacy single-config fallback (same ref).
        guard remoteAgentBackendRef == ref else { return nil }
        return remoteAgentCertFingerprint
    }

    // MARK: - Active-conversation pointer (PER-DEVICE — Watch App Group)
    //
    // Mirrors the iOS `SettingsManager.resolveActiveConversationID(now:)` /
    // `recordActiveConversation(_:)` semantics. The pointer is PER-DEVICE by
    // design: it lives in the Watch's App-Group UserDefaults (shared with the
    // widget-extension process for cold ControlWidget launches), NOT iCloud
    // KVS — a Mac/iPhone-side write must never steer which thread the wrist
    // continues, and vice versa. (The old KVS placement documented a
    // cross-device-convergence goal that was wrong by design AND never worked:
    // iOS never mirrored these keys to KVS.) Written by IMPLICIT (headless)
    // captures only — the pinned in-thread composer is EXPLICIT and must not
    // retarget the quick lane. The pointer selects which `Conversation`
    // a Watch capture appends to within the session-continuation policy
    // window; past it the caller mints a fresh conversation. NEVER sent on
    // the wire. Key strings match the iOS Constants for greppability,
    // but the stores are disjoint by construction (each device's App Group is
    // local to it). The policy below still arrives via the iPhone-only KVS
    // courier — iPhone and Watch deliberately share ONE policy value.

    /// Resolve the active conversation pointer for a Watch capture, gated by the
    /// user's session-continuation policy (`sessionContinuationPolicy()`). Returns
    /// the stored `Conversation.id` IFF a pointer exists AND the policy says to
    /// continue; otherwise nil (the caller mints a fresh conversation and records
    /// it). Mirrors the iOS `SettingsManager.resolveActiveConversationID(now:)`:
    /// the two extremes (`alwaysNew` / `alwaysContinue`) are branched, NOT compared
    /// arithmetically, and the timed cases clamp `elapsed` to 0 so a backward clock
    /// jump can't flip the decision.
    /// `now` is injectable for deterministic reasoning; production passes `Date()`.
    func resolveActiveConversationID(now: Date = Date()) -> UUID? {
        guard let raw = appGroupDefaults.string(forKey: Constants.remoteAgentActiveConversationIDKey),
              let id = UUID(uuidString: raw) else {
            return nil
        }
        let lastActivity = appGroupDefaults.double(forKey: Constants.remoteAgentActiveConversationActivityKey)
        // `double(forKey:)` returns 0 for a missing key — treat 0 as "no valid
        // stamp" so an ID written without a timestamp is never resolved fresh.
        guard lastActivity > 0 else { return nil }
        // Delegate to the policy's shared pure resolver — the same branch the iOS
        // `SettingsManager` uses, so the two surfaces can never drift.
        return sessionContinuationPolicy()
            .resolvedConversationID(id: id, lastActivity: lastActivity, now: now)
    }

    /// Record a successful Watch turn against `conversationID`, stamping the
    /// pointer's `lastActivityAt` to `now` so the next capture inside the TTL
    /// window continues this thread. Uses `timeIntervalSinceReferenceDate` to
    /// match `resolveActiveConversationID(now:)`. CALLER CONTRACT: implicit
    /// (headless) turns only — explicit (pinned-composer) turns must not
    /// retarget the quick lane (see the section comment above).
    func recordActiveConversation(_ conversationID: UUID, now: Date = Date()) {
        appGroupDefaults.set(conversationID.uuidString, forKey: Constants.remoteAgentActiveConversationIDKey)
        appGroupDefaults.set(now.timeIntervalSinceReferenceDate, forKey: Constants.remoteAgentActiveConversationActivityKey)
        // Hygiene: scrub the pre-redesign KVS copies of these keys (the
        // pointer used to live in iCloud KVS). Nothing reads them anymore;
        // idempotent removes keep stale values out of KVS audits and the
        // 1 MB quota.
        kvs.removeObject(forKey: Constants.remoteAgentActiveConversationIDKey)
        kvs.removeObject(forKey: Constants.remoteAgentActiveConversationActivityKey)
    }

    /// A reply can extend its own thread's window, but must never choose the
    /// next target after a new capture, gateway change or explicit clear.
    func refreshActiveConversationIfCurrent(_ conversationID: UUID, now: Date = Date()) {
        guard let raw = appGroupDefaults.string(forKey: Constants.remoteAgentActiveConversationIDKey),
              UUID(uuidString: raw) == conversationID else { return }
        appGroupDefaults.set(now.timeIntervalSinceReferenceDate, forKey: Constants.remoteAgentActiveConversationActivityKey)
    }

    /// Clear this Watch's OWN active-conversation pointer (both App-Group keys).
    /// Called when an accepted multi-envelope changes the Watch-effective default
    /// ref — mirroring the iOS `SettingsManager.setDefaultRemoteAgentRef` local
    /// clear so the next headless capture mints a FRESH thread on the new default
    /// instead of reviving the prior thread on its old bound gateway within the
    /// continuation TTL. App-Group only (the pointer never lived in live KVS);
    /// idempotent (a no-pointer state stays a no-op).
    func clearActiveConversation() {
        appGroupDefaults.removeObject(forKey: Constants.remoteAgentActiveConversationIDKey)
        appGroupDefaults.removeObject(forKey: Constants.remoteAgentActiveConversationActivityKey)
    }

    // MARK: - Session-continuation policy

    /// Watch read of the session-continuation policy. Falls back to
    /// `SessionContinuationPolicy.default` (`.minutes30`) when no value is stored
    /// or the stored raw value is unknown (forward-compat). The iPhone owns this
    /// preference (its Watch override, else its own per-device value); it is
    /// delivered Watch-ward in the multi-gateway broadcast envelope's
    /// `sessionPolicy` slot and cached by `updateRemoteAgents(multi:)` into the
    /// App Group, so a cold-launch ControlWidget converse path resolves the
    /// active-conversation pointer without an iPhone round-trip. Mirrors the iOS
    /// `SettingsManager.getSessionContinuationPolicy()` and the read-priority of
    /// `readRepliesAloud()`.
    func sessionContinuationPolicy() -> SessionContinuationPolicy {
        // App-Group (envelope-couriered) is PRIMARY. iCloud KVS is a one-time
        // legacy seed for the first cold launch right after the update (before
        // any new-format envelope arrives) — the iPhone no longer writes it.
        if let raw = appGroupDefaults.string(forKey: Constants.sessionContinuationPolicyKey),
           let value = SessionContinuationPolicy(rawValue: raw) {
            return value
        }
        if let raw = kvs.string(forKey: Constants.sessionContinuationPolicyKey),
           let value = SessionContinuationPolicy(rawValue: raw) {
            return value
        }
        return SessionContinuationPolicy.default
    }

    // MARK: - "Enable on Watch" master switch

    /// Cached "Enable on Watch" flag backing `isWatchEnabled()`. Stored (and
    /// `@Observable`-tracked) so the launchpad's per-render reads are pure
    /// memory — a live probe would be a cross-process KVS read on every body
    /// evaluation. Default ON (a never-written flag reads as ON).
    private var watchEnabledCache = true

    /// Whether the agent surface is enabled on this Watch. Default ON when the
    /// iPhone has never written the flag. iPhone writes `Constants.watchEnabledKey`
    /// to iCloud KVS + applicationContext; the Watch suppresses the
    /// ControlWidget/record action when this returns false. Pure memory read —
    /// the cache refreshes via `loadFromiCloudKVS` (init + the KVS external-
    /// change observer), `updateFromContext` (the low-latency courier), and
    /// `WatchSessionManager.applyEnvelopePayload` (KVS-observer-miss heal).
    func isWatchEnabled() -> Bool { watchEnabledCache }

    /// Recompute the cached master switch from durable stores. iCloud KVS
    /// FIRST (the uncached read this cache replaced was KVS-only, and the
    /// iPhone's `setWatchEnabled` ALWAYS writes KVS but can only courier the
    /// applicationContext while `WCSession` is `.activated` — so a mirror-first
    /// read would let a stale mirror permanently shadow a KVS-only toggle; no
    /// envelope carries this flag, so nothing would ever heal it). The
    /// App-Group mirror (written by `updateFromContext`) covers only the
    /// install where KVS never syncs at all (`ubiquityIdentityToken` is nil on
    /// watchOS); the courier itself writes `watchEnabledCache` directly, so a
    /// fresh delivery wins the instant it lands regardless of KVS lag.
    func refreshWatchEnabledCache() {
        if kvs.object(forKey: Constants.watchEnabledKey) != nil {
            watchEnabledCache = kvs.bool(forKey: Constants.watchEnabledKey)
        } else if appGroupDefaults.object(forKey: Constants.watchEnabledKey) != nil {
            watchEnabledCache = appGroupDefaults.bool(forKey: Constants.watchEnabledKey)
        } else {
            // A never-written flag must read as ON, not the `bool(forKey:)`-
            // default of false — so probe object presence first.
            watchEnabledCache = true
        }
    }

    // MARK: - Read replies aloud (wrist toggle, iPhone-hosted)

    /// Whether replies to headless (ControlWidget/Action Button) and in-app
    /// Ask captures auto-speak on arrival / on notification-tap open. Default
    /// OFF when the iPhone has never written the flag (presence-probe first —
    /// here a never-written flag must read as OFF, the opposite polarity of
    /// `isWatchEnabled`). composer sends never consult this (in-chat hard rule).
    ///
    /// Source priority: the **WCSession-delivered App-Group mirror** is primary
    /// (reliable — `WatchSessionManager.applyEnvelopePayload` writes it on every
    /// broadcast + settings-pull, the same channel STT/gateway settings ride);
    /// iCloud KVS is the cold-launch fallback only. KVS-alone was the original
    /// courier and proved unreliable on watchOS (the flag often never arrived →
    /// arrival auto-speak silently stayed OFF). Presence-probe BOTH layers so a
    /// never-written flag still reads as OFF.
    func readRepliesAloud() -> Bool {
        if appGroupDefaults.object(forKey: Constants.watchReadRepliesAloudKey) != nil {
            return appGroupDefaults.bool(forKey: Constants.watchReadRepliesAloudKey)
        }
        if kvs.object(forKey: Constants.watchReadRepliesAloudKey) == nil { return false }
        return kvs.bool(forKey: Constants.watchReadRepliesAloudKey)
    }

    /// Persist the WCSession-couriered "Replies on Apple Watch" toggle to the
    /// App-Group mirror (read FIRST by `readRepliesAloud()`). Called from
    /// `WatchSessionManager.applyEnvelopePayload` on every broadcast / pull, so
    /// both ON and OFF land reliably without waiting on iCloud KVS.
    func cacheReadRepliesAloud(_ speak: Bool) {
        appGroupDefaults.set(speak, forKey: Constants.watchReadRepliesAloudKey)
    }

    /// Both options are opt-in and device-specific. A gateway explicitly
    /// set to complete replies on the paired phone vetoes either option.
    /// Never apply a partial snapshot from an older phone.
    func cacheStreamingOptions(from payload: [String: Any]) {
        let latest = appGroupDefaults.double(forKey: Constants.watchStreamingRevisionKey)
        guard let revision = payload[Constants.watchStreamingRevisionKey] as? Double else {
            // Previous iPhone versions send only the arrival toggle.
            if latest == 0, let read = payload[Constants.watchReadRepliesAloudKey] as? Bool {
                cacheReadRepliesAloud(read)
            }
            return
        }
        guard revision.isFinite, revision > latest,
              let read = payload[Constants.watchReadRepliesAloudKey] as? Bool,
              let text = payload[Constants.watchStreamRepliesKey] as? Bool,
              let speech = payload[Constants.watchStartSpeakingEarlyKey] as? Bool,
              let blocked = payload[Constants.watchDisableStreamingRefsKey] as? [String] else { return }
        cacheReadRepliesAloud(read)
        appGroupDefaults.set(text, forKey: Constants.watchStreamRepliesKey)
        appGroupDefaults.set(speech, forKey: Constants.watchStartSpeakingEarlyKey)
        appGroupDefaults.set(blocked, forKey: Constants.watchDisableStreamingRefsKey)
        appGroupDefaults.set(revision, forKey: Constants.watchStreamingRevisionKey)
    }

    func streamingOptions(
        for ref: String, source: WatchCaptureSource?, active: Bool,
        conversationID: UUID, inFlightConversationID: UUID?
    ) -> WatchReplyStream.Options? {
        guard active, source != nil, conversationID == inFlightConversationID,
              let blocked = appGroupDefaults.object(forKey: Constants.watchDisableStreamingRefsKey) as? [String],
              !blocked.contains(ref) else { return nil }
        let text = appGroupDefaults.bool(forKey: Constants.watchStreamRepliesKey)
        let speech = WatchAutoSpeakVerdict.shouldAutoSpeak(
            source: source,
            replyConversationID: conversationID,
            inFlightConversationID: inFlightConversationID,
            toggleOn: readRepliesAloud() && appGroupDefaults.bool(forKey: Constants.watchStartSpeakingEarlyKey)
        )
        return text || speech ? .init(showText: text, speak: speech) : nil
    }

    // MARK: - First-run welcome (one-time, Watch-local)

    /// Whether the one-time Watch welcome (`WatchOnboardingView`) has already
    /// been shown+dismissed on this install. App-Group ONLY — device-local
    /// first-run state, never couriered from the iPhone and never mirrored to
    /// iCloud KVS (the wrist is the sole writer, and KVS is unreliable on
    /// watchOS). Defaults false (unseen) via the bare `bool(forKey:)` read — a
    /// never-written flag correctly reads as "not yet seen".
    func hasSeenOnboarding() -> Bool {
        appGroupDefaults.bool(forKey: Constants.watchOnboardingSeenKey)
    }

    /// Mark the one-time Watch welcome as seen so it never shows again. Called
    /// ONLY from the "Got it" tap (never on mere appearance), so a killed or
    /// interrupted first launch re-shows the screen.
    func markOnboardingSeen() {
        appGroupDefaults.set(true, forKey: Constants.watchOnboardingSeenKey)
    }

    // MARK: - iCloud KVS

    private func loadFromiCloudKVS() {
        // Read locally cached values (no synchronize — avoids blocking main thread).
        // `preferredLanguage` stays UNguarded — non-secret latest-value courier;
        // the envelope never carries it, so there is no fresher state to stomp.
        if let lang = kvs.string(forKey: Constants.sttPreferredLanguageKVSKey), !lang.isEmpty {
            preferredLanguage = lang
        }

        // "Enable on Watch" master switch — latest-value semantics like
        // `preferredLanguage` (no envelope carries it, so no timestamp guard);
        // recomputed here so the KVS external-change observer path refreshes
        // the render-path cache.
        refreshWatchEnabledCache()

        // Cold-launch hydration — guarded by `lastEnvelopeTimestamp == 0` (no
        // envelope applied THIS process) so an observer-fired mid-session reload
        // can never stomp a fresher envelope value with KVS's eventually-
        // consistent copy.
        if lastEnvelopeTimestamp == 0 {
            // Active preset ID: the KVS slot is a cold-launch mirror only — the
            // atomic envelope is the sole live source (WCSession
            // atomicity). Hydrating it unguarded used to let a KVS-change
            // reload roll an applied envelope's preset back to the stale
            // synced value (parity fix with the customModel/TTS hydrates below).
            if let presetID = kvs.string(forKey: Constants.sttActivePresetIDKVSKey), !presetID.isEmpty {
                activePresetID = presetID
            }

            // Feature 1 (Custom STT): rehydrate the active preset's custom model
            // override from the Watch App Group (where the last accepted envelope
            // mirrored it) so a fresh ControlWidget process resolves the override
            // before any live envelope arrives.
            let stored = appGroupDefaults.string(forKey: Self.activeCustomModelKey)
            activeCustomModel = (stored?.isEmpty == false) ? stored : nil

            // TTS cold-launch hydration: rehydrate the active TTS provider +
            // voice override from the Watch App Group (where the last accepted
            // envelope mirrored them) so a fresh ControlWidget process resolves
            // the same TTS state before any live envelope arrives. The TTS API
            // key is in-memory only (no durable Watch source) — a cold-launch
            // TTS path falls back to Apple's synthesizer until the first
            // envelope re-delivers the key, matching the STT in-memory posture.
            let storedTTS = appGroupDefaults.string(forKey: Self.activeTTSProviderIDKey)
            activeTTSProviderID = (storedTTS?.isEmpty == false)
                ? storedTTS!
                : Constants.ttsActiveProviderIDDefault
            let storedVoice = appGroupDefaults.string(forKey: Self.ttsVoiceKey)
            ttsVoice = (storedVoice?.isEmpty == false) ? storedVoice : nil
            let storedTTSModel = appGroupDefaults.string(forKey: Self.ttsCustomModelKey)
            ttsCustomModel = (storedTTSModel?.isEmpty == false) ? storedTTSModel : nil
        }

        // Cold-launch hydration: resolve the remote-agent config from durable
        // stores so a fresh ControlWidget process has URL+backend+fingerprint
        // before any live envelope arrives. Only hydrate fields the live envelope
        // hasn't already set (`lastRemoteAgentEnvelopeTimestamp == 0` = no
        // envelope this process), so a KVS-change reload never clobbers a fresher
        // envelope.
        //
        // ORDER: this config hydrate runs BEFORE the persisted-high-water
        // rehydrate below, because both share the `== 0` guard — bumping the
        // high-water first would make this branch see a non-zero value and skip
        // cold-launch config resolution.
        //
        // Suppressed after an accepted teardown until the next real envelope.
        if lastRemoteAgentEnvelopeTimestamp == 0,
           !appGroupDefaults.bool(forKey: Self.remoteAgentTornDownKey) {
            hydrateRemoteAgentFromDurableStores()
        }

        // Retirement records hydrate UNCONDITIONALLY — outside the teardown
        // suppression above and outside its `== 0` guard. They hand back no
        // address and no credential, only display identity, so they cannot
        // restore a connection; and a teardown is precisely the moment they
        // matter most, since every gateway that could name a conversation is now
        // forgotten.
        if let data = appGroupDefaults.data(forKey: Constants.retiredGatewayBadgesKey),
           let list = try? JSONDecoder().decode([RetiredGatewayBadge].self, from: data) {
            retiredGatewayBadges = list
        }

        // Persisted high-water hydration: rehydrate the remote-agent monotonic
        // timestamp from the Watch App Group AFTER the durable-store config
        // hydrate (so its `== 0` guard above still fires) but BEFORE any queued
        // envelope is applied — a queued `transferUserInfo` envelope is delivered
        // only after this singleton finishes constructing. This makes a relaunch
        // after an accepted envelope reject an OLD queued replay that would
        // otherwise regress the effective default. Only hydrate while the
        // in-memory value is still 0 (no envelope accepted this process) so an
        // observer-fired reload can't reset a fresher in-memory high-water; the
        // accept paths re-persist this slot, so it is never staler than memory.
        if lastRemoteAgentEnvelopeTimestamp == 0 {
            let storedHighWater = appGroupDefaults.double(forKey: Self.lastRemoteAgentEnvelopeTimestampKey)
            if storedHighWater > lastRemoteAgentEnvelopeTimestamp {
                lastRemoteAgentEnvelopeTimestamp = storedHighWater
            }
        }

        // Trigger sync in background — observer reloads when new data arrives
        let store = kvs
        Task.detached {
            store.synchronize()
        }
    }

    /// Only the paired phone's snapshot can associate an address with a Watch
    /// credential. A stale KVS address can override a changed gateway, or revive
    /// a removed one whose token was deliberately retained. Even on first launch,
    /// wait for the envelope if no local address exists.
    private func hydrateRemoteAgentFromDurableStores() {
        if remoteAgentBackendRef == nil {
            // A legacy install only ever stored a built-in raw value here.
            let rawBackend = appGroupDefaults.string(forKey: Constants.remoteAgentBackendKey)
            if let rawBackend, RemoteAgentRef(rawString: rawBackend) != nil {
                remoteAgentBackendRef = rawBackend
            }
        }
        // Cold-launch hydrate the custom roster from the Watch App Group FIRST so
        // the per-custom URL/cert hydration below has the known-customs index.
        if customGateways.isEmpty,
           let data = appGroupDefaults.data(forKey: Constants.customGatewaysRegistryKey),
           let list = try? JSONDecoder().decode([CustomGateway].self, from: data) {
            customGateways = list
        }
        if remoteAgentURL == nil {
            let rawURL = appGroupDefaults.string(forKey: Constants.remoteAgentURLKey)
            if let rawURL, !rawURL.isEmpty, let url = URL(string: rawURL) {
                remoteAgentURL = url
            }
        }
        if remoteAgentCertFingerprint == nil {
            let fp = appGroupDefaults.string(forKey: Constants.remoteAgentCertFingerprintKey)
            if let fp, !fp.isEmpty {
                remoteAgentCertFingerprint = fp
            }
        }

        // Per-ref cold-launch hydration. Rebuild the per-ref
        // URL + cert + model caches from the Watch App Group. Built-ins
        // come from `allCases`; customs from the roster hydrated above. Only fill
        // when the caches are still empty (no multi-envelope this process) so a
        // KVS-change reload can't stomp a fresher envelope.
        if remoteAgentURLs.isEmpty {
            var urls: [String: URL] = [:]
            var certs: [String: String] = [:]
            var models: [String: String] = [:]
            var schemes: [String: RemoteAgentAuthScheme] = [:]
            var ready: [String: Bool] = [:]
            var laneIDs: [String: String] = [:]
            var returnCapable: [String: Bool] = [:]
            for backend in RemoteAgentBackend.allCases {
                let ref = RemoteAgentRef.builtin(backend).rawString
                let rawURL = appGroupDefaults.string(forKey: Constants.remoteAgentURLKey(for: backend))
                if let rawURL, !rawURL.isEmpty, let url = URL(string: rawURL) {
                    urls[ref] = url
                }
                if let model = appGroupDefaults.string(forKey: Constants.remoteAgentModelKey(for: .builtin(backend))),
                   !model.isEmpty {
                    models[ref] = model
                }
                if let fp = appGroupDefaults.string(forKey: Constants.remoteAgentCertFingerprintKey(for: backend)),
                   !fp.isEmpty {
                    certs[ref] = fp
                }
                if let rawScheme = appGroupDefaults.string(forKey: Constants.remoteAgentAuthSchemeKey(for: backend)) {
                    schemes[ref] = RemoteAgentAuthScheme.from(rawValue: rawScheme)
                }
                // Readiness: Watch App Group only (the envelope-couriered copy,
                // written above). Absent → not persisted; leave the key out so
                // `remoteAgentFileTransferReady(for:)` defaults false.
                if let r = appGroupDefaults.object(forKey: Constants.fileTransferAvailableKey(for: .builtin(backend))) as? Bool {
                    ready[ref] = r
                }
                // Lane identity: Watch App Group only (envelope-couriered). A
                // ControlWidget cold launch can dispatch before any envelope
                // arrives, and an unstamped turn is unrecoverable forever — so
                // this hydrate is the difference between a chip that shows up
                // late and one that never can.
                if let laneID = appGroupDefaults.string(forKey: Constants.fileServerLaneIDKey(for: .builtin(backend))),
                   !laneID.isEmpty {
                    laneIDs[ref] = laneID
                }
                // Return capability: Watch App Group only (envelope-couriered),
                // and the ONLY one of these three whose absence is the permissive
                // answer. Hydrating it matters most on exactly the launch that
                // hydrates the lane identity — a ControlWidget cold start can
                // dispatch before any envelope arrives, and without this read the
                // wrist would fall back to "capable" and name a folder on the one
                // kind of server that has already proved it can never list one.
                if let capable = appGroupDefaults.object(
                    forKey: Self.fileServerReturnCapableKey(for: .builtin(backend))
                ) as? Bool {
                    returnCapable[ref] = capable
                }
            }
            // Custom refs (URL + cert in the Watch App Group only — the multi
            // envelope is the sole source; iOS does not KVS-write custom URLs to
            // the Watch's store. Model comes from the roster entry).
            for gateway in customGateways {
                let ref = gateway.ref.rawString
                if let rawURL = appGroupDefaults.string(forKey: Constants.remoteAgentURLKey(for: gateway.ref)),
                   !rawURL.isEmpty, let url = URL(string: rawURL) {
                    urls[ref] = url
                }
                if let fp = appGroupDefaults.string(forKey: Constants.remoteAgentCertFingerprintKey(for: gateway.ref)),
                   !fp.isEmpty {
                    certs[ref] = fp
                }
                if let model = gateway.model, !model.isEmpty {
                    models[ref] = model
                }
                if let rawScheme = appGroupDefaults.string(forKey: Constants.remoteAgentAuthSchemeKey(for: gateway.ref)) {
                    schemes[ref] = RemoteAgentAuthScheme.from(rawValue: rawScheme)
                }
                if let r = appGroupDefaults.object(forKey: Constants.fileTransferAvailableKey(for: gateway.ref)) as? Bool {
                    ready[ref] = r
                }
                if let laneID = appGroupDefaults.string(forKey: Constants.fileServerLaneIDKey(for: gateway.ref)),
                   !laneID.isEmpty {
                    laneIDs[ref] = laneID
                }
                if let capable = appGroupDefaults.object(
                    forKey: Self.fileServerReturnCapableKey(for: gateway.ref)
                ) as? Bool {
                    returnCapable[ref] = capable
                }
            }
            remoteAgentURLs = urls
            remoteAgentCertFingerprints = certs
            remoteAgentModels = models
            remoteAgentAuthSchemes = schemes
            remoteAgentFileTransferReadyByRef = ready
            remoteAgentFileLaneIDByRef = laneIDs
            remoteAgentFileReturnCapableByRef = returnCapable
        }
        if remoteAgentDefaultBackendRef == nil {
            // DEVICE-LOCAL: the Watch default now comes from the couriered +
            // persisted envelope (`updateRemoteAgents` writes the Watch-effective
            // default to the App Group), NOT a live KVS read — mirroring the
            // iPhone's device-local posture. Read the App Group ONLY here so a
            // LATE iCloud-KVS write (from another device's old global default)
            // can't change THIS Watch's default after a relaunch.
            var rawDefault = appGroupDefaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey)
            // Legacy seed (AT MOST ONCE): the very first launch of this build on a
            // Watch that pre-dates device-local persistence has no App-Group value
            // yet but may carry the old KVS-synced default. Read KVS once, then
            // immediately mirror it into the App Group so every subsequent read —
            // including observer-fired reloads — is App-Group-only and a later KVS
            // write never steers the default again.
            if rawDefault == nil,
               let kvsDefault = kvs.string(forKey: Constants.remoteAgentDefaultBackendKVSKey),
               RemoteAgentRef(rawString: kvsDefault) != nil {
                appGroupDefaults.set(kvsDefault, forKey: Constants.remoteAgentDefaultBackendKVSKey)
                rawDefault = kvsDefault
            }
            // Accept any valid ref string (built-in OR custom) — no enum gate, so
            // a custom default round-trips on cold launch.
            if let rawDefault, RemoteAgentRef(rawString: rawDefault) != nil {
                remoteAgentDefaultBackendRef = rawDefault
            }
            // App Group ONLY, and only when the slot exists: an absent slot is a
            // pair that has never couriered the flag, which means CHOSEN. Read
            // beside the ref it qualifies so a cold-launched headless capture
            // never sees one without the other.
            if appGroupDefaults.object(forKey: Constants.remoteAgentDefaultBackendChosenKey) != nil {
                remoteAgentDefaultBackendChosen =
                    appGroupDefaults.bool(forKey: Constants.remoteAgentDefaultBackendChosenKey)
            }
        }
    }

    private func observeChanges() {
        // Deliberately NOT gated on `FileManager.default.ubiquityIdentityToken`:
        // that token tracks iCloud DRIVE availability, and iCloud Drive doesn't
        // exist on watchOS — so it is ALWAYS nil there, which made the old
        // guard dead-code this observer on every Watch (KVS changes never
        // triggered a reload). NSUbiquitousKeyValueStore itself is supported
        // on watchOS 9+; observing on a device without iCloud is harmless
        // (the notifications simply never fire).
        changes.observe { [weak self] _ in
            Task { @MainActor in self?.loadFromiCloudKVS() }
        }
    }
}
