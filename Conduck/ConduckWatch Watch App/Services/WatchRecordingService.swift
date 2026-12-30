// SPDX-License-Identifier: Apache-2.0

// Conduck — the wrist's capture + converse state machine.
//
// Two facts govern everything below.
//
// 1. A HEADLESS trigger (Action Button / ControlWidget) resolves WHERE the turn
//    lands at trigger time, BEFORE the microphone arms — so a pointer or
//    default-gateway change mid-recording can never reroute a turn, and a
//    gateway the wrist cannot send to refuses without ever recording. Refusing
//    late is expensive in a way the user feels: they have already spoken, the
//    audio is captured, and STT has usually already been billed.
// 2. Resolution is a VALUE, never a state write. `resolveHeadlessCaptureTarget`
//    runs BEFORE the liveness ladder in `WatchNoteView.drainCoordinatorIfNeeded`,
//    so a resolver that assigned `state` itself could stomp a live turn. The
//    caller owns the ordering; the resolver only answers the question.
//
// The wrist never substitutes a working gateway for one that cannot send. The
// iPhone deliberately couriers its REAL default even when that default is
// broken, because swapping in a different server would move a wrist capture
// onto an agent the user never chose. Both sides hold that line on purpose.

import AVFoundation
import SwiftUI
import WatchConnectivity
import WatchKit

/// State machine for the watchOS recording + agent round-trip pipeline.
/// Drives the Conduck capture + reply surface on Apple Watch.
enum WatchRecordingState: Equatable {
    case idle
    /// Mic is being armed (permission + scene-active poll + audio-session
    /// activation). Shows "Starting…". Distinct from `.recording`: the mic is
    /// NOT yet live, so the `.start` haptic + recording visuals are withheld
    /// until `AVAudioRecorder` genuinely begins. Lets the capture overlay
    /// render immediately on the thread push without falsely claiming the user
    /// can speak.
    case arming
    case recording
    /// STT in flight (transcribing the captured audio).
    case uploading
    /// Agent hop in flight after STT succeeded — the "thinking…" state.
    /// `startedAt` drives the elapsed-time indicator + wrist-drop restoration.
    case waiting(startedAt: Date)
    case error(message: String)

    /// Coarse phase label for diagnostics — the case NAME only, never the
    /// associated `startedAt` Date or `.error` message. Drives the
    /// state-transition chokepoint in `state.didSet`.
    var phaseKind: String {
        switch self {
        case .idle:      return "idle"
        case .arming:    return "arming"
        case .recording: return "recording"
        case .uploading: return "uploading"
        case .waiting:   return "waiting"
        case .error:     return "error"
        }
    }
}

/// Which of the wrist's two capture lanes a recording belongs to.
///
/// A SEPARATE AXIS from `WatchCaptureTarget`, not another case of it, and the
/// separation is the safety property: a target answers "which conversation",
/// and every answer it can give ends at a gateway. Work has no conversation, no
/// gateway and no dispatch — folding it in as a third case would put the one
/// destination that must never reach a gateway inside the type whose whole job
/// is to name one.
///
/// `chat` is the ABSENT value everywhere it is persisted or put on a wire, so a
/// blob or a payload that predates Work keeps its original meaning exactly.
enum WatchCaptureDestination: String, Codable, Sendable {
    case chat
    case work
}

/// The terminal line a Work capture leaves on the wrist. Work never reaches
/// `.waiting` and never produces a reply, so it has no use for the recording
/// state machine's tail — this is the whole of what the capture view renders
/// once the microphone is done.
enum WatchWorkCaptureOutcome: Equatable, Sendable {
    /// The iPhone published the RECORDING to the desk.
    case saved
    /// The iPhone was not reachable in time. The clip is durably queued on this
    /// watch and settles on its own; nothing was lost and nothing is asked of
    /// the person beyond bringing the phone back into range.
    case deferredToPhone
    /// The iPhone answered with a transcript but no durability stamp (a build
    /// that predates the Work destination). The words are on the desk; the
    /// recording is not.
    case savedWordsOnly
    /// The iPhone holds the recording and had no words for it — transcription
    /// settled against this clip, so none are coming from here. The opposite
    /// half of `savedWordsOnly`: nothing is on the desk, and the phone's retry
    /// card is where the note gets made.
    case savedWithoutWords
    /// Refused, with the sentence to show. Carries the message rather than a
    /// code so the capture view renders one line without a second switch.
    case refused(reason: String)
}

extension WatchWorkCaptureOutcome {
    /// The line a settled Work relay leaves on the wrist.
    ///
    /// ONE mapping for both settlement paths — the live continuation in
    /// `runRelay` and the deferred one the queue reconciles — because the two
    /// drifting apart is precisely how a screen ends up saying something the
    /// banner beside it contradicts. `nil` for `.converseHop`: a chat ask has
    /// no Work line, and this lane never shows one for it. `nil` too for
    /// `.receiptContradictsDestination`: nothing was settled, so every sentence
    /// this type can produce would be a claim about a capture that is still
    /// waiting.
    nonisolated static func forSettlement(
        _ settlement: AppleRelayPendingQueue.RelaySettlement
    ) -> WatchWorkCaptureOutcome? {
        switch settlement {
        case .converseHop, .receiptContradictsDestination: return nil
        case .workAcknowledged: return .saved
        case .workRecordingOnly: return .savedWithoutWords
        case .workWordsOnly: return .savedWordsOnly
        }
    }
}

/// Why a Work capture cannot start right now. Asked BEFORE the microphone arms,
/// because both answers are things the person can act on and neither is worth
/// discovering after they have already spoken.
enum WatchWorkCaptureRefusal: Error, Equatable {
    /// Another turn owns the state machine.
    case busy
    /// The relay queue is full of captures still waiting on the iPhone. Work
    /// entries are eviction-exempt (deleting one would destroy the only copy of
    /// a recording), so the pressure is answered here instead.
    case queueFull

    /// The sentence for the wrist. `busy` reuses no existing string because the
    /// existing busy refusals are silent — the Ask button just declines — while
    /// this lane has a view of its own that must say something.
    var message: String {
        switch self {
        case .busy:
            return String(
                localized: "watch.work.refusal.busy",
                defaultValue: "Finish what you’re doing first, then try again."
            , bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .queueFull:
            return String(
                localized: "watch.work.refusal.queueFull",
                defaultValue: "Work is waiting for your iPhone. Bring it nearby first."
            , bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }
}

/// Where a quick-capture turn should land, resolved at TRIGGER time so a
/// pointer / default-gateway change mid-recording can never silently reroute
/// the turn (the gateway ref is captured the moment the trigger fires).
///
/// `.existing` targets an already-persisted conversation; `.new` is a DRAFT
/// shell that has NO conversationID yet — persistence is deferred to the first
/// non-empty transcript (the lazy mint in `resolveActiveConversationAndBackend`),
/// at which point the draft adopts the real id by matching its own capture
/// request against `WatchRecordingService.lastMintOutcome`.
enum WatchCaptureTarget: Hashable {
    case existing(UUID)
    /// A brand-new conversation to be minted lazily, bound to `backendRef`
    /// (a `RemoteAgentRef` rawString captured at trigger time).
    case new(backendRef: String)
}

/// The trigger-time verdict for a HEADLESS capture: a target to record into,
/// or a refusal to show without ever arming the microphone.
///
/// A refusal is a VALUE, not a state write. The drain ladder in
/// `WatchNoteView.drainCoordinatorIfNeeded` orders three facts that can all be
/// true at once — a live turn owns the machine, the master switch is off, the
/// default gateway cannot send — and only the last of them may write `state`.
/// A resolver that set `.error` itself would run BEFORE that ladder and could
/// stomp a `.waiting` turn's thinking view, or orphan a hot mic on a
/// `.recording` machine (`stopRecording` guards `state == .recording`, so
/// nothing could ever stop it). `HeadlessDrainDecision.disabledError`'s own doc
/// comment records that exact hazard for the master switch; this carries the
/// message so the same ordering holds for the gateway.
///
/// "NO DEFAULT CHOSEN" IS A DISTINCT READING, and the envelope says so. The
/// `defaultBackendRef` slot is required non-empty, so when the iPhone has no
/// stored pointer it carries the compatibility fallback — which may itself be
/// configured on the wrist. The companion `defaultBackendChosen` flag is what
/// keeps the wrist from reading that fallback as a choice and sending every
/// headless capture to a gateway the user never picked, binding each new
/// conversation to it for good (I1). The wrist refuses with the unnamed sentence
/// instead; the phone is where the choice is made.
enum WatchHeadlessCaptureResolution: Equatable {
    case capture(WatchCaptureTarget)
    /// Refused before the mic. `message` is the user-facing sentence, already
    /// resolved (name looked up from the couriered roster).
    case refused(message: String)

    /// The target, or nil when this is a refusal. Lets the caller consult the
    /// drain ladder for its ORDER without special-casing the refusal arm.
    var captureTarget: WatchCaptureTarget? {
        if case .capture(let target) = self { return target }
        return nil
    }
}

/// A gateway refusal raised BEFORE anything is minted or appended, carrying the
/// sentence the user should read. A plain `AppError` cannot: the honest message
/// names the gateway, and `AppError`'s cases are shared with surfaces that must
/// not be renamed from the wrist.
struct WatchGatewayRefusal: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// What `startCapture(boundTo:requestID:)` did — an OUTCOME the caller can act
/// on, never a state the caller has to re-derive.
///
/// The distinction that matters is `alreadyRunning` vs `refusedBusy`, and it
/// exists because ONE capture is deliberately started TWICE. The headless
/// `.pushAndStart` arm starts the service at the push site (spec: Watch
/// recording is service-driven, independent of navigation) and the pushed
/// thread's auto-start `.task` starts it AGAIN — the second call is the healthy
/// belt-and-suspenders duplicate, not a failure. Without the request id both
/// arrive at the same `guard state == .idle` refusal, so a draft that reacted to
/// "refused" by dismissing itself would dismiss every headless capture the
/// instant it appeared. Matching the request id tells the two apart, which is
/// what makes reacting to a GENUINE refusal safe.
enum WatchCaptureStartOutcome: Equatable {
    /// The mic is arming for this request.
    case started
    /// This exact request is already live (the deliberate duplicate start).
    /// The caller owns the turn — proceed exactly as for `.started`.
    case alreadyRunning
    /// A DIFFERENT turn owns the machine. Nothing was armed, no pin was
    /// touched; a draft pushed for this request has nothing to wait for.
    case refusedBusy
}

/// The conversation a capture request minted, stamped with the request that
/// owns it — the durable half of the draft-adoption contract.
///
/// A draft thread shell is pushed BEFORE its conversation exists and has to
/// learn the real id later. Reading the live pin cannot do that job: the pin is
/// non-nil only between the mint and the reply, so a draft that is not
/// rendering across that whole window observes nil → nil and waits forever.
/// This value is written at the mint and NEVER cleared, so the draft can read
/// it late — on a resume, on a remount, on any invalidation edge.
///
/// The `requestID` is what makes never-clearing safe. Adoption is a match, not
/// a read: a draft takes this id only when the outcome carries ITS request, so
/// a mint belonging to some other turn — a deferred relay drain replaying an
/// older capture, a relaunched background-STT process — can never be adopted by
/// a draft that happens to be on screen with a nil id.
struct WatchCaptureMintOutcome: Equatable {
    /// The capture request that minted it (the `WatchRoute.capture` nonce).
    let requestID: UUID
    let conversationID: UUID
}

@Observable
@MainActor
final class WatchRecordingService {
    /// Shared instance. The background converse delegate
    /// (`WatchAudioUploader.handleConverseCompletion`) routes the reply to this
    /// singleton so the open thread refreshes (`.conversationsDidChange`); the
    /// `WatchNoteView` + thread read the same instance. A singleton (not a
    /// per-view `@State`) so the two background hops +
    /// the views share one state machine.
    static let shared = WatchRecordingService()

    var state: WatchRecordingState = .idle {
        didSet {
            // Provenance-flag hygiene: `lastErrorIsRelayDeferral` is only
            // meaningful while ITS toast is the visible `.error`. ANY
            // transition (to `.idle`, to a DIFFERENT `.error`, into a fresh
            // capture) invalidates it — the single branch that sets the flag
            // (the relay-timeout path in `runRelay`) does so immediately
            // AFTER assigning `state`, so clear-then-set ordering is correct
            // by construction.
            lastErrorIsRelayDeferral = false

            // The `.uploading` watchdog is scoped to ONE uninterrupted
            // `.uploading` phase — any transition away means the stall it
            // guards against already resolved (delegate completion, cancel,
            // reply takeover). Cancelling here, at the chokepoint, covers
            // every exit site without scattering disarm calls.
            if oldValue == .uploading, state != .uploading {
                uploadingWatchdogTask?.cancel()
                uploadingWatchdogTask = nil
            }

            // State-transition chokepoint (observability): log coarse PHASE
            // changes only. Guard on `phaseKind` so the deliberate
            // `.waiting`→`.waiting` re-assignment (deferred-relay occupancy) and
            // same-value re-sets stay silent. Error CAUSES are logged separately
            // at each `.error` site — here the message is already a user string,
            // not the underlying code.
            let oldKind = oldValue.phaseKind
            let newKind = state.phaseKind
            if oldKind != newKind {
                WatchLog.note(.state, "state", ["from": oldKind, "to": newKind, "turn": turnTag])
            }
        }
    }
    var recordingTime: TimeInterval = 0

    /// True iff the CURRENT `.error` is the relay-deferral toast ("Sent to
    /// iPhone…"). Provenance gate for the deferred-relay machinery
    /// (`AppleRelayPendingQueue.drain` / `.reconcile`): deferred dispatch may
    /// run — and the toast may be auto-cleared — ONLY when the error on
    /// screen is this specific one. An unrelated error toast must never be
    /// stomped by background relay work (that's why the gate is provenance-
    /// based, not any-`.error`). Set ONLY by `runRelay`'s timeout branch;
    /// cleared by every other state transition (see `state.didSet`).
    private(set) var lastErrorIsRelayDeferral = false

    /// Gate for deferred-relay dispatch (queue drain + late-reply reconcile):
    /// the deferred machinery may take over the live state machine when it is
    /// idle OR when the only thing on screen is the relay-deferral toast —
    /// which the deferred work itself resolves (defect: the old `.idle`-only
    /// drain gate deadlocked behind the timeout toast until the user tapped
    /// X). Any OTHER state (live capture/upload/wait, an unrelated error)
    /// refuses; entries stay queued and the next idle edge re-fires them.
    var canAcceptDeferredDispatch: Bool {
        switch state {
        case .idle:
            return true
        case .error:
            return lastErrorIsRelayDeferral
        case .arming, .recording, .uploading, .waiting:
            return false
        }
    }
    /// Which lane the live capture belongs to. Set by EVERY capture entry point
    /// (never inferred), so a Work capture cannot leak its destination into the
    /// next chat ask and a chat ask cannot inherit Work's relay forcing.
    /// Observable: the capture surfaces render different tails for the two.
    private(set) var captureDestination: WatchCaptureDestination = .chat

    /// The terminal line for the most recent Work capture, or nil when there is
    /// nothing to report. A SEPARATE channel from `state` on purpose: Work
    /// settles minutes after the machine has returned to `.idle` (a deferred
    /// relay), and every case of `WatchRecordingState` is switched
    /// exhaustively across the wrist's views — a Work case added there would be
    /// a source change in every one of them for a value none of them mean.
    private(set) var workCaptureOutcome: WatchWorkCaptureOutcome?

    /// WHICH Work capture `workCaptureOutcome` describes — the route nonce the
    /// launchpad minted, which is also the value the capture screen was pushed
    /// with. The screen renders the line only when the two match.
    ///
    /// Without it the outcome is a process-wide singleton, and the wrist can
    /// hold several deferred Work captures at once: one settling would repaint
    /// whatever capture's screen happened to be open with a verdict that is not
    /// its own — "Saved to Work." over a recording still sitting on the wrist.
    private(set) var workCaptureID: UUID?

    /// The relay claim token that same capture was queued under. The settlement
    /// arrives from the queue naming the TOKEN (the reply may land in a process
    /// that never saw the capture), so this is the only thing that can tell a
    /// settlement for the displayed capture from a settlement for a sibling.
    private(set) var workRelayRequestID: String?

    /// True between the soft-warning fire and the hard cap. Drives the
    /// orange timer + "1 min left" label in the recording view.
    var nearMaxDuration: Bool = false

    /// Speaks agent replies through TTS (route-aware). Owned here so the
    /// foreground reply path and the tap-to-speak button share one synthesizer.
    let speech = WatchReplySpeaker()

    /// Conversation persistence this service resolves/mints/appends/restores
    /// through. Internal-with-default seam: production always uses the shared
    /// CloudKit-backed store; tests inject `ConversationStore(inMemory: true)`
    /// so the lifecycle/mint paths run without the persistent container.
    /// (`ConversationHistoryAssembler`, a shared cross-target file, keeps its
    /// own `.shared` read — the seam covers this service's direct calls.)
    var store: ConversationStore = ConversationStore.shared

    /// Foreground STT transport seam (default: the real
    /// `WatchNetworkClient.uploadSTT`). Injectable so the cancel-supersede
    /// contract in `runSTTUpload` is unit-testable without a network.
    var sttUpload: @MainActor (WatchSTTRequest, STTProvider) async throws -> STTResponse = { request, provider in
        try await WatchNetworkClient.uploadSTT(request: request, provider: provider)
    }

    /// iPhone-relay transport seam (default: the real
    /// `AppleSpeechRelayCoordinator.relay`). Injectable so the relay leg's
    /// cancel-supersede contract in `runRelay` is unit-testable without a
    /// paired iPhone or a live `WCSession` — the relay branch is the DEFAULT
    /// STT path (`apple-on-device`), so its cancel behaviour is the one most
    /// users depend on.
    var relayTranscribe: @MainActor (String, URL, String?, String?, WatchCaptureDestination) async throws -> RelayReply = { requestID, audioFileURL, language, providerID, destination in
        try await AppleSpeechRelayCoordinator.shared.relay(
            requestID: requestID,
            audioFileURL: audioFileURL,
            language: language,
            providerID: providerID,
            destination: destination
        )
    }

    /// Record-session activation seam (default: the real off-main
    /// `activateRecordSession` audio-server IPC). Injectable so the arm
    /// Task's post-activation stale-guard and failure paths are
    /// unit-testable without an audio server.
    var recordSessionActivator: @Sendable () async throws -> Void = {
        try await WatchRecordingService.activateRecordSession()
    }

    /// Mic-permission seam (default: the real TCC request). Injectable so
    /// the arm Task can run past the permission gate in a unit-test host,
    /// where the system prompt would otherwise park it indefinitely.
    var recordPermissionRequest: @MainActor () async -> Bool = {
        await AVAudioApplication.requestRecordPermission()
    }

    /// Audio-session ownership arbiter (seam: tests inject a private
    /// coordinator with an observable, inert `deactivate` closure).
    var sessionCoordinator: WatchAudioSessionCoordinator = .shared

    /// The recorder's live ownership tenure; non-nil exactly while this
    /// service holds the session claim. Always dropped via
    /// `releaseSessionClaim`, whose release posture branches on
    /// `sessionConfigured`.
    private(set) var sessionClaim: WatchAudioSessionCoordinator.Claim?

    /// True once the live tenure's `.record` config has actually committed
    /// through the coordinator's FIFO lane. Gates the release posture in
    /// `releaseSessionClaim`: a configured tenure releases PLAIN (the
    /// `.record` session staying active is deliberate); an unconfigured
    /// tenure that dies must release-and-deactivate — its claim may have
    /// superseded a live TTS turn whose `.playback + .duckOthers` config is
    /// still the session's active state, and without the guarded
    /// deactivation the user's ducked music never comes back. Reset at every
    /// new claim in `_startRecording`.
    private var sessionConfigured = false

    /// Monotonic capture-supersede token. Bumped by `cancelRecording()`; the
    /// STT-stage chain re-checks it after every await — the arm Task in
    /// `_startRecording`, `runSTTUpload`'s two exits (foreground),
    /// `WatchAudioUploader.handleSTTCompletion` (background fallback), and
    /// `runRelay` after its reply await (iPhone relay) — so a cancelled turn
    /// can never resurrect into a thread the user never chose. The
    /// `.waiting`-stage converse hop is deliberately NOT gated (wrist-drop
    /// resilience), nor is the DEFERRED Apple-relay drain (deferred
    /// delivery is the feature there — and a cancel removes its queue entry
    /// outright, so there is nothing left to drain).
    private(set) var captureGeneration = 0

    /// Bumped whenever a capture retires WITHOUT having minted a conversation
    /// (explicit cancel, mis-tap/too-short discard, empty transcript). A draft
    /// (`.new`) thread view observes this to pop itself back off the nav stack
    /// — the service stays navigation-blind; it only states the outcome.
    /// Deliberately an outcome COUNTER, not state inference: increments
    /// survive SwiftUI observation coalescing (a suspended view still sees
    /// old ≠ new exactly once on resume), and the minted path never touches
    /// it, so a wrist-down mint→reply race can never read as a discard. NOT
    /// bumped by `dismissError()` — that also runs as an internal
    /// error-supersede (new-attempt entry points, the relay-success
    /// auto-clear), where a bump would pop a LIVE draft mid-mint.
    private(set) var captureDiscardCount = 0

    /// The in-flight `processRecording` pipeline Task (read → compress → STT →
    /// converse chain). Stored so `cancelRecording()` can actually cancel it;
    /// `.cancel()` propagates into the async foreground URLSession upload.
    private var processTask: Task<Void, Never>?

    /// Claim token of the relay entry this capture durably enqueued, while it
    /// is in flight. The relay Task is deliberately detached from `processTask`
    /// (wrist-drop resilience), and the queue is enqueue-first durable — so the
    /// generation bump ALONE cannot stop it: after a relaunch the generation
    /// resets to 0 and the drain would ship a turn the user cancelled. Holding
    /// the id lets `cancelRecording()` CLAIM the entry, which is what makes the
    /// cancel authoritative (removes it, deletes the queued audio, cancels any
    /// outstanding transfer). Nil whenever no relay is in flight.
    private var pendingRelayRequestID: String?

    /// Wall-clock stamp of the `.recording` state flip. Feeds the double-tap
    /// grace window in `stopRecording()`. Read only under
    /// `state == .recording`, and every flip re-assigns it first — so a stale
    /// value can never classify a later capture.
    private var recordingStartedAt: Date?

    /// In-memory watchdog for a live-app `.uploading` stall (background STT
    /// handed off, delegate never returns). Armed by
    /// `fallbackSTTToBackgroundUpload`; cancelled by `state.didSet` on ANY
    /// transition away from `.uploading`. `.uploading` does not survive a
    /// relaunch (only the `.waiting` marker persists), so in-memory is enough.
    private var uploadingWatchdogTask: Task<Void, Never>?

    /// `private(set)`: the arm stale-guard contract ("no recorder for a dead
    /// turn") is asserted directly in `WatchArmActivationTests`.
    private(set) var audioRecorder: AVAudioRecorder?
    private var recordingTimer: Timer?
    /// Soft-warning timer fires at `maxAudioDuration - warningOffset`.
    private var warningTimer: Timer?
    /// Hard auto-stop timer fires at `maxAudioDuration` and calls `stopRecording()`.
    /// Necessary because `AVAudioRecorder.record(forDuration:)` stops the *recorder*
    /// at the cap but does not advance the service's state machine without a
    /// `AVAudioRecorderDelegate`, which we don't currently wire on watchOS.
    private var maxDurationStopTimer: Timer?
    private var recordingFileURL: URL?
    private var interruptionObserver: Any?

    /// Compressed audio kept for background fallback retry
    private var compressedAudioData: Data?
    private var compressedAudioFormat: AudioFormat?

    /// When set, the next converse hop binds to THIS conversation and skips both
    /// the in-app-Ask hint AND the session-continuation pointer resolution —
    /// drives the "continue this thread from the composer" path. Set by
    /// `startRecording(boundTo:)` and `sendTypedText(_:into:)`. Cleared in EVERY
    /// terminal/reset site (success, error, cancel, retry-give-up) so a stuck
    /// value can never re-route a later headless capture into the wrong thread.
    private var pendingConversationID: UUID?

    /// Stamping verdict carried alongside `pendingConversationID`: true when
    /// the pin was set by an IMPLICIT capture (`startCapture(boundTo:
    /// .existing)` — the headless trigger continuing the quick lane, which
    /// must extend the pointer TTL), false when set by the EXPLICIT in-thread
    /// composer / deferred-drain entries, which must never retarget the
    /// per-device quick-capture pointer. Read by the resolver's bound path;
    /// meaningless while the pin is nil.
    private var pendingPinStampsQuickPointer = false

    /// The conversation id minted by the lazy resolver for a `.new` capture
    /// target (where `pendingConversationID` started nil). Binds the OPEN
    /// thread's busy banner + capture overlay to "this" conversation while the
    /// turn is live. Cleared on every terminal/reset boundary alongside
    /// `pendingConversationID` — it is a live pin, not a record of what
    /// happened, so a draft must never depend on catching it (see
    /// `lastMintOutcome`, which is the durable half).
    private var mintedConversationID: UUID?

    /// The capture request that owns the live turn — the `WatchRoute.capture`
    /// nonce the trigger minted, threaded through `startCapture`. Cleared on
    /// every terminal/reset boundary alongside `pendingConversationID`.
    ///
    /// A deferred-relay drain has no route nonce, so it mints one of its own
    /// (`deferredHopRequestID`) and holds THIS the same way a capture does. The
    /// two things ownership answers are both wanted there: an older turn's
    /// completion must not release the machine under a hop that has not minted
    /// yet (`liveTurnOwns`), and a start that arrives mid-hop must be refused.
    /// What the deferred hop must NOT get is an adoptable mint, which is why
    /// `recordMint` compares the two ids rather than merely testing this for nil.
    private var captureRequestID: UUID? {
        didSet {
            // The deferred token is a FLAVOUR of the request id, never a second
            // owner: whoever replaces the request id — a capture entry point, a
            // terminal clear — ends the deferred hop's claim in the same write.
            // Expressed once here so no clear site can forget it.
            if captureRequestID != deferredHopRequestID { deferredHopRequestID = nil }
        }
    }

    /// The request id a DEFERRED dispatch minted for itself, when one owns the
    /// machine right now.
    ///
    /// It exists because a deferred hop is unpinned for its whole first
    /// suspension — `startDeferredConverseHop` sets `.waiting` synchronously,
    /// but the conversation is only created several awaits later — and an
    /// unowned `.waiting` reads to `liveTurnOwns` as a RESTORED wait, whose
    /// reply the machine may be released for. An older Chat reply landing in
    /// that window returned the machine to `.idle`, a Work capture started on
    /// top of it, and the resumed hop then wrote `.waiting` over a live
    /// recording whose Stop no longer saved anything.
    ///
    /// Set BEFORE the first suspension and always in the same write as
    /// `captureRequestID`; read only by `recordMint`, which must keep the
    /// deferred mint unowned (see `lastMintOutcome`).
    private var deferredHopRequestID: UUID?

    /// The last mint, stamped with the request that owns it. Written at the mint
    /// and DELIBERATELY NEVER CLEARED — a draft that was suspended across its
    /// own mint→reply window has to be able to read this after the fact, and
    /// every clear boundary is inside exactly that window. Staleness is harmless
    /// because adoption matches on `requestID` rather than merely reading the id.
    private(set) var lastMintOutcome: WatchCaptureMintOutcome?

    /// Monotonic count of conversations minted by a capture. Purely an
    /// INVALIDATION EDGE for a draft that was not rendering: an increment leaves
    /// a durable difference a resumed view still sees (old ≠ new), where the
    /// pin's nil → id → nil returns to its old reading and is observed as no
    /// change at all. Correctness comes from the `requestID` match in
    /// `lastMintOutcome`, never from this counter — it only says "look again".
    private(set) var captureMintCount = 0

    /// True iff the in-flight turn is a typed (no-audio) send. Drives the
    /// `watch-text` modality stamp on the user-turn append; voice path leaves
    /// this false → stamps `watch-voice`.
    private var pendingTypedSend: Bool = false

    /// Where the in-flight turn ENTERED the pipeline (headless / Ask /
    /// composer voice / composer text); nil when no turn is latched. Used
    /// at dispatch and at the top of `handleBackgroundReply` to feed the pure
    /// `WatchAutoSpeakVerdict`. Latched at every entry point; cleared on every
    /// terminal/reset boundary alongside the other pending markers, so a stale
    /// tag can never classify a later, unrelated reply.
    private var captureSource: WatchCaptureSource?

    /// One volatile live turn, keyed by its candidate reply ID. The thread
    /// may observe this but only the uploader writes a permanent reply.
    private(set) var liveReply: WatchReplyStream?

    /// watchOS may still report .active in the Always On state. Only
    /// trade background delivery for streaming while the corresponding
    /// thread is actually visible. A new draft may not have adopted its
    /// conversation ID yet, so also try its immutable capture nonce.
    @ObservationIgnored private var visibleThread: (owner: UUID, id: UUID?, capture: UUID?)?

    func setThreadVisibility(owner: UUID, id: UUID?, capture: UUID?, visible: Bool) {
        if visible {
            visibleThread = (owner, id, capture)
            if let liveReply, !canStream(to: liveReply.conversationID) { liveReply.detachSpeech() }
        } else if visibleThread?.owner == owner {
            // Drop even a pending first sentence. A stale visibility callback
            // from a previous view cannot revoke the current view's audio.
            liveReply?.detachSpeech()
            visibleThread = nil
        }
    }

    func canStream(to id: UUID) -> Bool {
        guard let visibleThread else { return false }
        if let threadID = visibleThread.id { return threadID == id }
        return visibleThread.capture != nil && visibleThread.capture == captureRequestID
    }

    /// Local correlation id for the in-flight wrist turn, minted at trigger
    /// time and logged (as a short prefix via `turnTag`) across
    /// capture → STT → converse → reply/error so ONE session is greppable
    /// end-to-end. NEVER sent to the gateway. Mirrored to the App Group at
    /// converse-start (`persistInFlight`) so a wrist-drop restoration
    /// re-attaches the same id. Cleared on every terminal/reset boundary.
    private var inFlightTurnID: UUID?

    /// Redacted, safe-to-log tag for `inFlightTurnID` — its 8-char prefix, or
    /// "-" when no turn is latched.
    private var turnTag: String { inFlightTurnID.map(WatchLog.shortID) ?? "-" }

    /// Emit the `capture.start` milestone for the just-latched turn. Caller has
    /// already set `captureSource` + `inFlightTurnID`.
    private func logCaptureStart(_ via: String) {
        WatchLog.note(.capture, "capture.start", [
            "turn": turnTag,
            "via": via,
            "src": captureSource.map { String(describing: $0) } ?? "?"
        ])
    }

    /// Derived: true while we have a thread-bound turn in flight. Lets the
    /// thread view show its inline "Thinking…" indicator above the composer
    /// without leaking state-machine internals to the VM.
    var isBusy: Bool {
        switch state {
        case .arming, .recording, .uploading, .waiting: return true
        case .idle, .error: return false
        }
    }

    /// True while audio capture is being armed or is genuinely live for the
    /// in-flight target. Drives the dominant capture overlay in the thread.
    var isCapturing: Bool {
        switch state {
        case .arming, .recording: return true
        default: return false
        }
    }

    /// The conversation the in-flight turn targets, if any. Lets the thread view
    /// gate its capture overlay + busy indicator on "this thread specifically"
    /// so an unrelated headless capture in another thread doesn't surface here.
    /// Prefers the explicit composer pin; falls back to the id minted for a
    /// `.new` draft target so the DRAFT thread shell adopts the real id the
    /// instant the resolver creates it.
    var inFlightConversationID: UUID? {
        pendingConversationID ?? mintedConversationID
    }

    /// Record a lazy mint. The three values move TOGETHER — the live pin, the
    /// durable outcome, and the invalidation edge — so no caller can bump one
    /// without the others and leave a draft reading a half-written mint.
    ///
    /// The outcome is stamped only when a CAPTURE request owns the turn. A
    /// deferred-relay drain or a relaunched background-STT hop reaches the same
    /// resolver without ever calling `startCapture`, and its mint is recorded as
    /// belonging to nobody — which is exactly right: a draft on screen waiting
    /// for its OWN turn must not adopt a conversation minted for an older,
    /// unrelated one.
    ///
    /// "Nobody" is a comparison rather than a nil test because a deferred hop
    /// DOES hold `captureRequestID` — it has to, or an older turn's reply
    /// releases the machine under it — with an id no route ever handed out.
    private func recordMint(_ conversationID: UUID) {
        mintedConversationID = conversationID
        captureMintCount += 1
        guard let requestID = captureRequestID, requestID != deferredHopRequestID else { return }
        lastMintOutcome = WatchCaptureMintOutcome(
            requestID: requestID,
            conversationID: conversationID
        )
    }

    /// True iff a preserved audio capture exists to re-run. Drives the error
    /// view's affordance label: every converse-stage failure has NO file (STT
    /// success deletes it) and the relay paths hand the file to the pending
    /// queue or clean it up — `retry()` without a file is a reset, not a
    /// retry, so the button must not say "Try Again".
    var canRetry: Bool {
        recordingFileURL != nil
    }

    // MARK: - Capture-target entry point (unified Ask + headless)
    //
    // The single entry the navigation layer drives after pushing a (possibly
    // draft) `.capture(target)` thread. The target was resolved at TRIGGER time
    // (existing-vs-new + the gateway ref) so a pointer / default-gateway change
    // mid-recording cannot reroute the turn. Persistence stays LAZY: a `.new`
    // target mints nothing here — it sets the one-shot Ask-ref hint so the
    // resolver mints + binds to the captured ref at the first non-empty
    // transcript. An `.existing` target pins the converse hop to that id.

    /// Start an audio capture bound to `target`, on behalf of the capture
    /// request `requestID` (the `WatchRoute.capture` nonce the trigger minted).
    /// Drives `.arming` → `.recording` from the service independent of
    /// navigation (never gate the mic on the thread finishing its load). A
    /// lingering `.error` is superseded so a fresh capture is never bricked
    /// (mirrors iOS `recorder.dismissError()`).
    ///
    /// ONE request is deliberately started TWICE — at the push site and again
    /// by the pushed thread's auto-start `.task` — so the refusal branch reports
    /// `.alreadyRunning` for the caller's OWN request and `.refusedBusy` only
    /// when a different turn owns the machine. See `WatchCaptureStartOutcome`.
    @discardableResult
    func startCapture(boundTo target: WatchCaptureTarget, requestID: UUID) -> WatchCaptureStartOutcome {
        // Supersede a lingering error from a DIFFERENT turn, so a fresh capture
        // is never bricked — but NEVER this request's own. The push site starts
        // the capture and the pushed view starts it again; arming is async, so
        // the first attempt can already have failed ("Microphone access is
        // required", "Could not start recording") by the time the second call
        // lands. Superseding there would swallow the reason and silently re-arm,
        // turning one honest failure into two silent ones.
        if case .error = state, captureRequestID != requestID { dismissError() }
        // Guard-first (mirrors `startRecording(boundTo:)`): refuse BEFORE
        // mutating the pins/tag, so the direct-start headless path (the
        // no-remount fix) can never re-pin / re-label a turn that is already
        // live for another thread, and a refused start never leaves a stale
        // pin behind (the old flow set the pins, then `_startRecording`'s own
        // idle guard silently no-op'd without clearing them). `dismissError()`
        // above already reset a stale `.error` to `.idle`, so a recoverable
        // error still proceeds.
        guard state == .idle else {
            // The caller's OWN request is already live — the deliberate
            // duplicate start, not a refusal. Reported as such so a draft can
            // safely dismiss itself on a genuine refusal without dismissing
            // every healthy headless capture.
            if let live = captureRequestID, live == requestID {
                WatchLog.note(.capture, "capture.duplicate", ["via": "startCapture", "state": state.phaseKind])
                return .alreadyRunning
            }
            WatchLog.note(.capture, "capture.refused", ["via": "startCapture", "state": state.phaseKind])
            return .refusedBusy
        }
        captureRequestID = requestID
        inFlightTurnID = UUID()
        // Stamped, never inherited: the previous capture may have been Work,
        // and a chat ask that kept that lane would force the relay and settle
        // through a path that writes to the desk.
        captureDestination = .chat
        workCaptureOutcome = nil
        switch target {
        case .existing(let id):
            // Pin the converse hop to this conversation; clear any stale Ask
            // hint so the resolver takes the bound branch, not the mint branch.
            // The pin is IMPLICIT here (headless quick-lane continuation), so
            // it KEEPS stamping rights on the per-device pointer — unlike the
            // explicit composer pins below.
            WatchSettingsReader.shared.clearPendingInAppNewConversationBackend()
            pendingConversationID = id
            pendingPinStampsQuickPointer = true
            // `.existing` only arrives via the headless trigger's quick-lane
            // continuation (resolveHeadlessCaptureTarget) — auto-speak set.
            captureSource = .headless
        case .new(let backendRef):
            // Draft shell: no conversation minted yet. Stamp the captured ref so
            // the resolver's Ask-hint branch mints + binds to EXACTLY this
            // gateway (survives a relaunched background-STT process via the App
            // Group), and leave the pin nil so that branch is taken.
            WatchSettingsReader.shared.setPendingInAppNewConversationBackend(backendRef)
            pendingConversationID = nil
            pendingPinStampsQuickPointer = false
            // Nominally the in-app Ask flow. This branch ALSO serves a headless
            // trigger whose TTL pointer missed (a `.new` draft bound to the
            // default) — both sources are in the auto-speak set, so the
            // mislabel is harmless by construction.
            captureSource = .ask
        }
        pendingTypedSend = false
        mintedConversationID = nil
        logCaptureStart("startCapture")
        _startRecording()
        return .started
    }

    // MARK: - Work capture entry point
    //
    // The wrist's second lane. It shares the microphone, the compressor and the
    // relay with Chat and NOTHING else: no target is resolved, no gateway is
    // consulted, no conversation is pinned or minted, and no converse hop is
    // reachable from anything it produces. The iPhone parks the recording and
    // publishes its words; this watch only carries the clip there.

    /// Why a Work capture cannot start, or nil when it can. The UI asks FIRST
    /// so the refusal is a sentence on a button press rather than a discovery
    /// after the person has spoken.
    ///
    /// Two refusals, and the second is the one worth explaining: the relay
    /// queue is at its cap and every Work entry in it is eviction-exempt, so
    /// accepting this capture would force the queue to delete a recording that
    /// exists nowhere else. Refusing costs a sentence; accepting costs audio.
    func canStartWorkCapture() -> WatchWorkCaptureRefusal? {
        if state != .idle {
            // A lingering `.error` is not "busy": every capture entry point
            // supersedes one, so refusing here would brick the lane behind a
            // toast the person may never have seen.
            if case .error = state {} else { return .busy }
        }
        if AppleRelayPendingQueue.refusesNewWorkCapture(
            queueDepth: AppleRelayPendingQueue.shared.entryCount
        ) {
            return .queueFull
        }
        return nil
    }

    /// Start a Work capture on behalf of `requestID` (the route nonce the
    /// launchpad minted). Mirrors `startCapture(boundTo:requestID:)`: the same
    /// error supersede, the same idle guard, the same
    /// `alreadyRunning`-vs-`refusedBusy` distinction for the deliberate
    /// double start, and the same synchronous hand-off to `_startRecording`.
    ///
    /// A capacity refusal ALSO reports `.refusedBusy` — the outcome type says
    /// what happened to the machine, and nothing was armed either way — but
    /// leaves its sentence in `workCaptureOutcome` so the capture view can
    /// render it even if the caller never asked `canStartWorkCapture()`.
    @discardableResult
    func startWorkCapture(requestID: UUID) -> WatchCaptureStartOutcome {
        if case .error = state, captureRequestID != requestID { dismissError() }
        // The screen this start belongs to owns every line below, refusals
        // included — so the ownership stamp is written BEFORE the first exit,
        // and the previous capture's relay token goes with it (a settlement for
        // that one may still be in flight, and it no longer owns this screen).
        workCaptureID = requestID
        workRelayRequestID = nil
        guard state == .idle else {
            if let live = captureRequestID, live == requestID {
                WatchLog.note(.capture, "capture.duplicate", ["via": "startWorkCapture", "state": state.phaseKind])
                return .alreadyRunning
            }
            WatchLog.note(.capture, "capture.refused", ["via": "startWorkCapture", "state": state.phaseKind])
            workCaptureOutcome = .refused(reason: WatchWorkCaptureRefusal.busy.message)
            return .refusedBusy
        }
        if let refusal = canStartWorkCapture() {
            WatchLog.note(.capture, "capture.refused", ["via": "startWorkCapture", "why": String(describing: refusal)])
            workCaptureOutcome = .refused(reason: refusal.message)
            return .refusedBusy
        }
        captureRequestID = requestID
        inFlightTurnID = UUID()
        captureDestination = .work
        workCaptureOutcome = nil
        // Work owns none of the routing state. Clearing rather than leaving it
        // is the point: an unconsumed Ask hint or a stale composer pin would
        // otherwise ride along and give this capture a conversation it must
        // never have.
        WatchSettingsReader.shared.clearPendingInAppNewConversationBackend()
        pendingConversationID = nil
        pendingPinStampsQuickPointer = false
        mintedConversationID = nil
        pendingTypedSend = false
        // No source: `captureSource` exists to decide whether a REPLY
        // auto-speaks, and Work produces no reply. Nil fails that verdict,
        // which is the correct answer rather than an absent one.
        captureSource = nil
        logCaptureStart("startWorkCapture")
        _startRecording()
        return .started
    }

    /// Drop the terminal line once the capture view has shown it (a dismissal,
    /// a return to the launchpad), so a later capture does not open on the
    /// previous one's outcome.
    func clearWorkCaptureOutcome() {
        workCaptureOutcome = nil
        // The ownership stamp goes with the line: the person has read this
        // capture's verdict and left, so a settlement that lands afterwards has
        // no screen to correct — it still posts its banner, which is what the
        // person actually reads by then.
        workCaptureID = nil
        workRelayRequestID = nil
    }

    /// Report a DEFERRED Work settlement — the queue resolved an entry whose
    /// capture view is long gone. Called by `AppleRelayPendingQueue`; the
    /// banner it posts alongside is what the person actually reads, and this
    /// keeps the wrist's own surface truthful if they are still looking at it.
    ///
    /// `requestID` is the settled entry's claim token, and it is CHECKED rather
    /// than assumed: the wrist can hold several deferred Work captures at once
    /// (they are exempt from both queue caps), so the one that settles is
    /// routinely not the one on screen. A mismatch is not an error — the banner
    /// has already gone out and the entry is durably settled; the only thing
    /// withheld is a line about a capture the person is not looking at.
    func noteWorkCaptureSettled(
        _ settlement: AppleRelayPendingQueue.RelaySettlement,
        requestID: String?
    ) {
        guard let requestID, let shown = workRelayRequestID, shown == requestID else {
            WatchLog.note(.capture, "work.settled.elsewhere", [
                "id": WatchLog.shortID(requestID ?? ""),
                "how": String(describing: settlement)
            ])
            return
        }
        guard let outcome = WatchWorkCaptureOutcome.forSettlement(settlement) else {
            // `.converseHop` — a chat ask, which has no Work line to write.
            return
        }
        workCaptureOutcome = outcome
    }

    /// Retire a Work capture's live leg with the line to show for it.
    ///
    /// Work goes straight back to `.idle` rather than parking in `.error` or
    /// `.waiting`: there is no reply coming and no gateway in flight, so the
    /// machine has nothing left to own, and leaving it occupied would refuse
    /// the next capture for no reason. The outcome travels on its own channel,
    /// which every capture entry point clears.
    private func finishWorkCapture(_ outcome: WatchWorkCaptureOutcome) {
        compressedAudioData = nil
        compressedAudioFormat = nil
        WatchRecordingCoordinator.shared.isRecordingFlowActive = false
        clearInFlight()
        captureDestination = .chat
        state = .idle
        recordingTime = 0
        // AFTER the reset: `clearInFlight` and the state write must not be able
        // to clear the line they exist to make room for.
        workCaptureOutcome = outcome
    }

    /// Trigger-time resolution for a HEADLESS capture (Action Button /
    /// ControlWidget). Answers with a target to record into, or a refusal to
    /// show without arming the microphone — and NEVER writes `state` (the
    /// caller owns the ordering; see `WatchHeadlessCaptureResolution`).
    ///
    /// THE POINTER BRANCH RUNS FIRST, and the gateway gate only after it misses.
    /// A capture that CONTINUES a live quick-lane thread never touches the
    /// default pointer — the send resolver appends to the thread's own sealed
    /// ref — so no verdict about the default may refuse it. The phone reached the
    /// same conclusion for the same reason: `CheckNetworkIntent` and
    /// `ConverseIntent` both ask `SharedInboxRouting.liveQuickCaptureCanContinue`
    /// before they look at the default's verdict.
    ///
    /// The rule itself: continue the quick-lane thread iff the per-device pointer
    /// is TTL-fresh AND that thread still exists AND it is still bound to the
    /// CURRENT default gateway AND that gateway is one this Watch can send to.
    /// The default-gateway re-check is mirrored from the resolver's pointer
    /// branch — the headless path resolves at trigger time and PINS, and the
    /// bound branch deliberately never re-checks (a pinned thread routes to its
    /// persisted ref verbatim), so without this mirror a re-pointed default would
    /// be ignored. Any miss → the gateway gate, then a `.new` draft bound to the
    /// default.
    ///
    /// The membership term is what keeps I1 intact: a thread bound to a gateway
    /// that is NOT set up here still falls through to the gate and still earns
    /// its refusal. Nothing is ever rerouted; cloning is the user's exit.
    func resolveHeadlessCaptureTarget() async -> WatchHeadlessCaptureResolution {
        let reader = WatchSettingsReader.shared
        // The Action Button can launch before the first signed entitlement
        // arrives. Only a roster above the allowance can lose routes to that race.
        if !ProSubscriptionStore.shared.hasLoadedAccess, reader.exceedsFreeGatewayAllowance {
            await ProSubscriptionStore.shared.awaitInitialAccess(maximumWait: .seconds(5))
        }
        // ONE `configuredBackendRefs()` read per press. It costs a Keychain
        // read per ref, and one press is the budget — `WatchNoteView` pays the
        // same cost at Ask time for the same reason (see `askGatewayRefs`).
        let configured = reader.configuredBackendRefs()
        if let pointerID = reader.resolveActiveConversationID(),
           let record = try? await store.fetchConversation(id: pointerID),
           Self.liveCaptureCanContinue(pointerBackend: record.backend,
                                       defaultBackendRef: reader.defaultBackendRef,
                                       configured: configured) {
            return .capture(.existing(pointerID))
        }
        if let refusal = headlessGatewayRefusal(configured: configured) {
            return .refused(message: refusal)
        }
        return .capture(.new(backendRef: reader.defaultBackendRef))
    }

    /// Whether a headless capture taken RIGHT NOW would land on a thread this
    /// Watch can actually send on — the wrist's SIBLING of the phone's
    /// `SharedInboxRouting.liveQuickCaptureCanContinue`.
    ///
    /// A SIBLING RATHER THAN A CALL because `SharedInboxRouting` is compiled into
    /// the iOS app target and the Watch app is a separate target that links none
    /// of it; there is no shared module between them to host one copy. So the
    /// two are kept honest by construction instead: this is a pure function over
    /// three values, and `WatchCaptureGuardTests` enumerates the same four device
    /// states its phone-side twin is enumerated over in `GigaActionPreflightTests`.
    /// Change one and the other's table has to change with it.
    ///
    /// Term by term against the phone:
    ///   - `resolveQuickCaptureConversation`'s TTL + row-exists checks are the
    ///     caller's `resolveActiveConversationID()` + `fetchConversation(id:)`;
    ///   - its `record.backend == effective.rawString` is `pointerBackend ==
    ///     defaultBackendRef`;
    ///   - `resolveExistingRow`'s snapshot-resolves-and-carries-a-token check is
    ///     `configured.contains`, because `configuredBackendRefs()` is built from
    ///     the same `remoteAgentConfig(for:)` map the converse hop routes on.
    ///
    /// An EMPTY `configured` set answers false, which hands the caller to the
    /// gate and its existing ambiguous-reading sentence (I3) — refusing under a
    /// Keychain blackout persists nothing and deletes nothing.
    static func liveCaptureCanContinue(
        pointerBackend: String,
        defaultBackendRef: String,
        configured: [String]
    ) -> Bool {
        guard pointerBackend == defaultBackendRef else { return false }
        return configured.contains(pointerBackend)
    }

    /// The sentence a headless turn must show instead of recording, or nil when
    /// the default gateway is a member of `configured` and the turn may
    /// proceed. `configured` is passed in so the caller's single
    /// `configuredBackendRefs()` read serves both questions.
    ///
    /// IT IS A GATE ON THE MINT, and both callers reach it only after the
    /// pointer branch has missed. A turn that continues an existing thread routes
    /// on that thread's own sealed ref and is none of this function's business.
    ///
    /// Three arms, and the distinctions between them are the whole point:
    ///
    /// - EMPTY configured set → the existing "set up on iPhone" sentence, with
    ///   its existing meaning. An empty set on the wrist is ALSO what a phone
    ///   that has not broadcast yet looks like, and what a cold-launched wrist
    ///   looks like before hydration completes, so the honest reading is "set
    ///   this up", not "your default is broken".
    /// - NON-EMPTY configured set and the iPhone reports NO CHOSEN DEFAULT → the
    ///   unnamed refusal. There is nothing to name: the couriered ref is the
    ///   iPhone's compatibility fallback, and when that fallback happens to be
    ///   configured here the membership test below would wave the turn through to
    ///   a gateway the user never picked — sealing the new conversation to it
    ///   permanently (I1). Checked BEFORE membership for exactly that reason.
    /// - NON-EMPTY configured set with the default missing from it → the named
    ///   refusal. The iPhone has working gateways; this one is not among them,
    ///   and picking a different default is one tap away.
    ///
    /// I3 posture: an empty configured set is an AMBIGUOUS reading, because
    /// secrets are `kSecAttrAccessibleAfterFirstUnlock` and a headless read
    /// before first unlock sees every gateway as unconfigured. Refusing here is
    /// safe under that ambiguity precisely because it is NON-DESTRUCTIVE — it
    /// persists nothing, deletes nothing, and repeats the sentence the user
    /// would have seen anyway. The routing read is the SAME map
    /// `remoteAgentConfig(for:)` consults at converse time, so refusing early
    /// can never lose a turn that would otherwise have succeeded; it only saves
    /// a recording and an STT round-trip.
    ///
    /// The name comes from the couriered roster, never from a URL and never
    /// from a raw ref (I5). `gatewayBadgeRoster` (not `customGateways`) unions
    /// RETIRED badges, so a custom the user just forgot on the iPhone still
    /// resolves to its real name instead of a generic label. When even that
    /// falls back to `genericCustomName` there is no honest name to print, so
    /// the sentence drops the name rather than guessing.
    private func headlessGatewayRefusal(configured: [String]) -> String? {
        let reader = WatchSettingsReader.shared
        let defaultRef = reader.defaultBackendRef
        let chosen = reader.hasChosenDefaultBackend
        if chosen, configured.contains(defaultRef) { return nil }
        guard !configured.isEmpty else {
            // xcstrings — the EXISTING key, reused verbatim. Reached whether or
            // not a default was chosen: with nothing configured the reading is
            // ambiguous (I3) and this is the sentence that fits either way.
            return String(localized: "Set up your personal AI on iPhone first.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
        guard chosen else {
            // Nothing to name — the iPhone has gateways and no chosen default.
            return String(localized: LocalizedStringResource(
                "watch.capture.noDefaultGatewayNamed",
                defaultValue: "Choose which AI new chats use, on your iPhone."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))  // xcstrings
        }
        let name: String? = RemoteAgentRef(rawString: defaultRef).map {
            RemoteAgentRefMetadata.shortDisplayName(for: $0, customs: reader.gatewayBadgeRoster)
        }
        if let name, name != RemoteAgentRefMetadata.genericCustomName {
            return String(localized: LocalizedStringResource(
                "watch.capture.defaultGatewayNotSetUp",
                defaultValue: "\(name) isn't available. Choose which AI new chats use, on your iPhone."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))  // xcstrings
        }
        return String(localized: LocalizedStringResource(
            "watch.capture.noDefaultGatewayNamed",
            defaultValue: "Choose which AI new chats use, on your iPhone."
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))  // xcstrings
    }

    // MARK: - Bound-conversation entry points (composer)
    //
    // Two new entry points the in-thread composer drives. Both pin the converse
    // hop to a SPECIFIC `conversationID` (the open thread) — distinct from the
    // always-new headless path (Action Button / ControlWidget / `GigaAction`),
    // which leaves `pendingConversationID` nil and falls through the existing
    // resolver. The headless path is byte-for-byte unchanged.

    /// Voice composer entry: start an audio recording whose transcript will be
    /// appended to `conversationID` on its stored backend (not a new thread).
    /// A lingering `.error` (the root error view sits BEHIND the thread push,
    /// so the user may never have seen it) must not brick the mic — a fresh
    /// capture supersedes it, mirroring iOS `recorder.dismissError()` semantics.
    func startRecording(boundTo conversationID: UUID) {
        if case .error = state { dismissError() }
        // Guard-first (the `sendTypedText` shape): `_startRecording()` would
        // refuse a non-idle state anyway, but by then this wrapper would have
        // already re-pinned + re-tagged a LIVE turn — e.g. a composer mic-tap
        // in thread Y while a headless turn for thread X is `.waiting` would
        // re-label X's turn `.composer` and silently cost it its legitimate
        // arrival auto-speak. Refuse before touching the pins.
        guard state == .idle else { return }
        captureDestination = .chat
        workCaptureOutcome = nil
        pendingConversationID = conversationID
        pendingPinStampsQuickPointer = false
        pendingTypedSend = false
        // Composer voice send — NEVER auto-speaks (in-chat hard rule).
        captureSource = .composer
        inFlightTurnID = UUID()
        logCaptureStart("startRecording")
        _startRecording()
    }

    /// Text composer entry: skip audio/STT entirely and run the converse hop
    /// directly with `text` as the user turn, into `conversationID`. A
    /// lingering `.error` is superseded like the voice entry above. Returns
    /// false when the send was a no-op (another turn genuinely in flight) so
    /// the composer keeps the draft instead of silently discarding it.
    @discardableResult
    func sendTypedText(_ text: String, into conversationID: UUID) async -> Bool {
        if case .error = state { dismissError() }
        guard state == .idle else { return false }
        // A NEW capture invalidates any unconsumed one-shot speak request —
        // this turn's reply must be decided on ITS OWN verdict, never inherit
        // a predecessor's. (Placed after the idle guard: a refused no-op send
        // must not drop a legitimately pending request.)
        AutoSpeakMailbox.shared.clear()
        captureDestination = .chat
        workCaptureOutcome = nil
        pendingConversationID = conversationID
        pendingPinStampsQuickPointer = false
        pendingTypedSend = true
        // Composer typed send — NEVER auto-speaks (in-chat hard rule).
        captureSource = .composerText
        inFlightTurnID = UUID()
        logCaptureStart("sendTypedText")
        await startConverseHop(transcript: text)
        return true
    }

    // MARK: - Recording

    /// Shared inner — `startRecording(boundTo:)` and `startCapture(boundTo:)`
    /// both land here. Pin lifecycle is the caller's responsibility (the bound
    /// wrappers set the pin first).
    ///
    /// Drives `.arming` synchronously up front so the capture overlay renders
    /// the instant the thread is pushed — the mic itself comes up off the main
    /// path (permission → scene-active poll → audio-session activation) and only
    /// then flips to `.recording` + fires the `.start` haptic.
    private func _startRecording() {
        guard state == .idle else { return }

        // A NEW capture invalidates any unconsumed one-shot speak request —
        // the mic must never start with a pending speak waiting to fire under
        // it (the thread view also stops its speaker on capture; this kills
        // the not-yet-spoken request the same way).
        AutoSpeakMailbox.shared.clear()

        // Mark the recording flow as active so the app's notification-permission
        // `.task` defers itself and avoids colliding with the mic prompt.
        WatchRecordingCoordinator.shared.isRecordingFlowActive = true

        // Show "Starting…" immediately (independent of nav / thread loading).
        state = .arming

        // B1: if no STT envelope has resolved this process and the iPhone is
        // reachable, kick the (coalesced, idempotent) settings pull NOW so its
        // round-trip overlaps mic-permission + recording + compression. By the
        // time the upload path resolves the STT provider the reply has usually
        // applied (lastEnvelopeTimestamp > 0), so the post-compression freshness
        // wait collapses to a short remainder instead of charging a full
        // round-trip to the user. Coalesces onto any activation/reachability
        // pull already running, so it never double-round-trips.
        if WatchSettingsReader.shared.lastEnvelopeTimestamp == 0, WCSession.default.isReachable {
            Task { _ = await WatchSessionManager.shared.pullSettingsFromPhone() }
        }

        // Ownership claim BEFORE the speaker stop — ordering is load-bearing:
        // `speech.stop()` drives the speaker's terminal release, and that
        // release must observe a SUPERSEDED claim so its deferred
        // `setActive(false)` no-ops. A TTS teardown racing the mic claim
        // would deactivate the session the recorder is about to configure
        // (dead capture).
        let claim = sessionCoordinator.claim(.recording)
        sessionClaim = claim
        // Fresh tenure — no config committed yet. A death before the
        // `.record` config lands must deactivate (duck-restore for a
        // superseded TTS turn), so the flag starts pessimistic.
        sessionConfigured = false

        // Any TTS playing in the open thread must yield the audio session
        // before we activate the recording category (guardrail 7). Best-effort;
        // the shared speaker stops in-flight playback synchronously.
        CoordinatorWatchResult.shared.close()
        CoordinatorWatchAction.stopSpeaking()
        speech.stop()

        // Supersede token + arm timestamp, captured BEFORE the async hops:
        // the token gates the Task against a cancel landing mid-arm; the
        // timestamp feeds the arm→record latency milestone.
        let generation = captureGeneration
        let armedAt = Date()

        Task {
            // Request mic permission
            let granted = await recordPermissionRequest()
            // Cancel-supersede: the user may have cancelled (overlay X /
            // composer) while the permission prompt was up — bail before any
            // state write, or a cancelled turn's arm Task would stomp the
            // `.idle` reset (and, past the session hop below, flip an
            // orphaned live mic back to `.recording`).
            guard generation == captureGeneration else { return }
            guard granted else {
                WatchLog.error(.capture, "mic.denied", ["turn": turnTag])
                releaseSessionClaim(claim)
                // xcstrings
                state = .error(message: String(localized: "Microphone access is required. Please enable it in Settings.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                WatchRecordingCoordinator.shared.isRecordingFlowActive = false
                return
            }

            // Wait briefly for the scene to become active before activating
            // the audio session. On a cold launch foregrounded by the
            // ControlWidget intent, `applicationState` can still be `.inactive`
            // when this Task runs; activating the session in that window can
            // fail intermittently.
            await Self.waitForActiveScene(maxWaitSeconds: 1.0, pollIntervalMs: 50)
            guard generation == captureGeneration else { return }

            do {
                // Configure + activate the record session through the
                // coordinator's FIFO config lane (the injectable seam runs
                // inside it). The lane keeps the audio-server IPC off the
                // main thread — on MainActor it stalls the navigation
                // transition, and a distressed audio daemon would freeze the
                // UI outright — AND re-checks the claim at ISSUE time, so a
                // superseded turn's queued config is skipped instead of
                // landing on a newer playback turn's session.
                let activator = recordSessionActivator
                let configured = try await sessionCoordinator.runConfig(for: claim) {
                    try await activator()
                }
                guard configured else {
                    // Claim superseded while the op queued — the coordinator
                    // never issued the IPC; the turn is dead regardless of
                    // the generation token.
                    bailStaleArm(releasing: claim)
                    return
                }
                // The `.record` config is committed — from here on this
                // tenure's release posture is PLAIN (the session staying
                // active in `.record` is deliberate), even if the turn dies
                // on the guards below.
                sessionConfigured = true

                // Cancel-supersede AFTER the activation await (second belt
                // behind the coordinator's claim gate): a cancel landing
                // while the IPC was in flight has already reset the machine —
                // bail silently, no error state, no recorder. The session
                // having activated for a dead turn is harmless: the `.record`
                // session staying active is the recorder's normal posture
                // anyway.
                if bailIfStaleArm(generation: generation, claim: claim) { return }

                // Create temp file. The `watch-capture-` prefix is load-bearing,
                // not cosmetic: this is the raw voice recording, and every
                // cleanup path for it is in-process (`cleanupRecordingFile`, the
                // upload defers). A jetsam or force-quit mid-turn therefore
                // orphans it, and only `TempScratchSweeper` can reclaim it — by
                // prefix. A bare UUID name is invisible to that sweep forever.
                let fileURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("watch-capture-\(UUID().uuidString)")
                    .appendingPathExtension("m4a")

                // Recording settings (M4A, 48kHz mono AAC — compressed to 16kHz before upload)
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                    AVSampleRateKey: 48000.0,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
                ]

                // Recorder init stays HERE, on MainActor — `AVAudioRecorder`
                // is non-Sendable and must never cross the `@concurrent`
                // activation hop above.
                let recorder = try AVAudioRecorder(url: fileURL, settings: settings)
                recorder.record(forDuration: Constants.maxAudioDuration)

                self.audioRecorder = recorder
                self.recordingFileURL = fileURL
                self.recordingTime = 0
                self.nearMaxDuration = false
                // Only NOW is the mic genuinely live — flip off `.arming` and
                // fire the start haptic (the overlay swaps "Starting…" for the
                // recording UI). Pairs with the `waitForActiveScene` poll above.
                // Flip timestamp BEFORE the state assignment so `stopRecording`
                // can never observe `.recording` without it.
                self.recordingStartedAt = Date()
                self.state = .recording

                // Haptic: recording started
                WKInterfaceDevice.current().play(.start)

                // Resume recording after audio session interruptions (e.g. wrist-down)
                observeInterruptions()

                // Start timer for elapsed time display
                startTimer()

                // Soft warning + hard auto-stop timers.
                scheduleDurationGuards()

                WatchLog.note(.capture, "recording.start", ["turn": turnTag, "armMs": Int(Date().timeIntervalSince(armedAt) * 1000)])
            } catch {
                // A stale throw (cancel landed while the activation IPC was
                // in flight, then the activator failed) is nobody's news —
                // the machine is already reset; surfacing an error here
                // would stomp the user's cancel.
                if bailIfStaleArm(generation: generation, claim: claim) { return }
                WatchLog.error(.capture, "recording.failed", ["turn": turnTag, "code": (error as NSError).code])
                releaseSessionClaim(claim)
                // xcstrings
                state = .error(message: String(localized: "Could not start recording.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                WatchRecordingCoordinator.shared.isRecordingFlowActive = false
            }
        }
    }

    /// Configures + activates the shared session for recording. `@concurrent`
    /// because both calls are audio-server IPC — hundreds of milliseconds
    /// routinely, seconds when the daemon is distressed — and on MainActor
    /// they stall the navigation transition the arm runs concurrently with.
    /// The synchronous `setActive(true)` is deliberate: only PLAYBACK
    /// sessions need the async `activate(options:completionHandler:)` API on
    /// watchOS (see the rationale in `WatchReplySpeaker`'s header); a
    /// `.record` session activates fine synchronously — the hop only moves
    /// the IPC off the main thread.
    @concurrent
    nonisolated static func activateRecordSession() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
    }

    /// Drops this service's session ownership. Release posture branches on
    /// whether the tenure's `.record` config ever committed:
    /// - configured → PLAIN release: the `.record` session staying active
    ///   after capture is its normal posture (the next speak re-categorizes
    ///   it anyway).
    /// - NOT configured → `releaseAndDeactivate`: the claim may have
    ///   superseded a live TTS turn whose `.playback + .duckOthers` config
    ///   is still the session's ACTIVE state — mic denied, a cancel during
    ///   arming, an activator throw, a stale bail all die here — and without
    ///   the guarded deactivation the user's ducked music never comes back.
    ///   Harmless no-op when the session was never active; the coordinator's
    ///   grace window + issue-time re-check keep it off any newer claimant.
    /// Token-scoped either way: a superseded turn's late bail can never drop
    /// a NEWER turn's live claim (stale tokens are coordinator no-ops).
    private func releaseSessionClaim(_ claim: WatchAudioSessionCoordinator.Claim?) {
        guard let claim else { return }
        if sessionConfigured {
            sessionCoordinator.release(claim)
        } else {
            sessionCoordinator.releaseAndDeactivate(claim)
        }
        if sessionClaim == claim { sessionClaim = nil }
    }

    /// Silent stale-arm exit shared by the arm Task's bail sites: log the
    /// milestone and drop the claim (posture decided by `sessionConfigured`)
    /// with no error state — a turn the user already cancelled must never
    /// surface a toast.
    private func bailStaleArm(releasing claim: WatchAudioSessionCoordinator.Claim) {
        WatchLog.note(.capture, "capture.staleArm", ["turn": turnTag])
        releaseSessionClaim(claim)
    }

    /// Returns `true` (after taking the stale-arm exit) when the turn died
    /// while an arm await was in flight — a cancel bumped the generation, or
    /// the machine already left `.arming`.
    private func bailIfStaleArm(generation: Int, claim: WatchAudioSessionCoordinator.Claim) -> Bool {
        guard generation != captureGeneration || state != .arming else { return false }
        bailStaleArm(releasing: claim)
        return true
    }

    /// Polls `WKApplication.applicationState` until `.active` or the timeout
    /// elapses. Used by recording and Coordinator speech to dodge an audio
    /// activation race when a cold launch is still transitioning.
    static func waitForActiveScene(maxWaitSeconds: TimeInterval, pollIntervalMs: UInt64) async {
        let deadline = Date().addingTimeInterval(maxWaitSeconds)
        while !Task.isCancelled, Date() < deadline {
            if WKApplication.shared().applicationState == .active { return }
            try? await Task.sleep(nanoseconds: pollIntervalMs * 1_000_000)
        }
    }

    func stopRecording() {
        guard state == .recording, let recorder = audioRecorder else { return }

        // Double-tap grace: a stop landing inside the mis-tap window after the
        // `.recording` flip is the trailing half of a double-tap (the capture
        // overlay mounts under the user's finger the instant arming
        // completes), not an intentional stop. Discard silently — no `.stop`
        // haptic, no upload, no error banner. The max-duration hard stop
        // (also a `stopRecording()` caller) fires minutes in, so it can never
        // land inside the window.
        let elapsed = recordingStartedAt.map { Date().timeIntervalSince($0) }
        if WatchCaptureGuard.isMisTapStop(elapsedSinceRecordingFlip: elapsed) {
            WatchLog.note(.capture, "capture.tooShort", [
                "turn": turnTag,
                "via": "grace",
                "ms": Int((elapsed ?? 0) * 1000)
            ])
            // `cancelRecording()` IS the discard: stops the recorder, removes
            // the file, clears pins/hint, resets `.idle`. Every capture
            // entry point re-establishes its own pins, so nothing the NEXT
            // capture needs is lost.
            discardTooShortCapture()
            return
        }

        recorder.stop()
        // Capture over — drop session ownership (plain release; the `.record`
        // session stays active) so a follow-up speak's terminal teardown is
        // arbitrated against a claim that actually exists.
        releaseSessionClaim(sessionClaim)
        stopTimer()
        cancelDurationGuards()
        removeInterruptionObserver()

        // Haptic: recording stopped
        WKInterfaceDevice.current().play(.stop)

        WatchLog.note(.capture, "recording.stop", ["turn": turnTag, "secs": String(format: "%.1f", recordingTime)])

        // Transition to processing
        processRecording()
    }

    /// Cancel an in-flight capture. Handles BOTH `.arming` (mic not yet live —
    /// `audioRecorder` is nil, the `?.stop()` is a no-op) and `.recording`.
    /// Because no conversation is minted until the first non-empty transcript, a
    /// cancel before any speech leaves ZERO conversation behind (no eager-mint,
    /// no delete-on-exit needed — guardrail 2).
    func cancelRecording() {
        // Snapshot BEFORE the reset below: only a cancel that actually retired
        // an active capture counts as a discard. `.idle`/`.error` entries (no
        // current caller, but defensive) must not bump `captureDiscardCount` —
        // a spurious bump would pop an unrelated live draft.
        let retiredActiveCapture: Bool
        switch state {
        case .idle, .error: retiredActiveCapture = false
        case .arming, .recording, .uploading, .waiting: retiredActiveCapture = true
        }
        // Supersede FIRST: bump the generation and kill the stored pipeline
        // Task so an in-flight STT upload can never resurrect this turn —
        // `.cancel()` propagates into the async foreground URLSession upload;
        // the generation gate covers the background-daemon fallback, whose
        // upload outlives Task cancellation. Explicit Stop also cancels
        // the foreground request and any prefetched audio immediately.
        // Wrist dim alone never invokes this path.
        if let liveReply {
            liveReply.cancel()
            clearInFlight()
        }
        captureGeneration += 1
        processTask?.cancel()
        processTask = nil
        // The iPhone-relay leg is enqueue-first durable and its Task is
        // deliberately detached from `processTask`, so neither the generation
        // bump nor the Task cancel can retire it — the queue would simply drain
        // the turn later (in a relaunched process the generation is 0 again).
        // CLAIMING the entry is the authoritative cancel: it removes the entry,
        // deletes the queued audio (a cancel must strand nothing on disk)
        // and cancels any outstanding WCSession transfer. Claim-nil is fine
        // (a racing reply already consumed the verdict).
        if let relayRequestID = pendingRelayRequestID {
            _ = AppleRelayPendingQueue.shared.claimEntry(requestID: relayRequestID)
            pendingRelayRequestID = nil
        }
        audioRecorder?.stop()
        // Release posture rides `sessionConfigured`: a cancel after the
        // `.record` config committed leaves the session alone (plain); a
        // cancel mid-arm — the config never landed — deactivates, so a
        // superseded TTS turn's `.duckOthers` posture can't outlive the
        // capture. The cancelled arm Task's own late bail no-ops on this
        // already-released token.
        releaseSessionClaim(sessionClaim)
        stopTimer()
        cancelDurationGuards()
        removeInterruptionObserver()
        cleanupRecordingFile()
        compressedAudioData = nil
        compressedAudioFormat = nil
        nearMaxDuration = false
        state = .idle
        recordingTime = 0
        // Back to the default lane, and the terminal line the user is
        // cancelling goes with it.
        captureDestination = .chat
        workCaptureOutcome = nil
        WatchRecordingCoordinator.shared.isRecordingFlowActive = false
        // A cancelled in-app Ask must not leave a stale pending-backend hint
        // that a later headless trigger would consume (no silent reroute).
        WatchSettingsReader.shared.clearPendingInAppNewConversationBackend()
        // Symmetric: a cancelled bound-conversation recording must drop the
        // pinned-thread hint too, or the NEXT capture (headless or otherwise)
        // would inherit it and land in the wrong thread.
        pendingConversationID = nil
        mintedConversationID = nil
        captureRequestID = nil
        pendingTypedSend = false
        captureSource = nil
        inFlightTurnID = nil
        if retiredActiveCapture {
            captureDiscardCount += 1
        }
    }

    /// The two SILENT discards — the double-tap grace window and the
    /// header-only byte floor — with the one line a Work capture needs.
    ///
    /// Chat needs none: its draft shell pops on `captureDiscardCount` and the
    /// overlay goes with it. Work has no draft and reports through
    /// `workCaptureOutcome`, which a cancel deliberately clears — so without
    /// this the capture screen would sit on "Saving…" forever after a mis-tap,
    /// which reads as a capture in progress rather than one that never was.
    private func discardTooShortCapture() {
        let wasWork = captureDestination == .work
        cancelRecording()
        if wasWork {
            workCaptureOutcome = .refused(reason: Self.workTooShortMessage)
        }
    }

    /// The mis-tap line. It says what to do differently rather than what went
    /// wrong, because nothing did: the person's finger landed twice, or the
    /// recorder never got a syllable.
    private static var workTooShortMessage: String {
        String(
            localized: "watch.work.tooShort",
            defaultValue: "That was too short to save. Try again and speak a little longer."
        , bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }

    // MARK: - Processing Pipeline

    private func processRecording() {
        guard let fileURL = recordingFileURL else {
            // xcstrings
            state = .error(message: String(localized: "Recording file not found.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            WatchRecordingCoordinator.shared.isRecordingFlowActive = false
            return
        }

        state = .uploading

        // Supersede token for the STT-stage chain, captured before the Task
        // so a cancel landing even before the body runs is still detected.
        // The Task itself is stored so `cancelRecording()` can cancel it
        // (which propagates into the async foreground upload).
        let generation = captureGeneration
        // Read the lane ONCE, beside the supersede token and for the same
        // reason: everything below suspends, and the pipeline must settle the
        // capture that entered it, not whichever one owns the machine later.
        let destination = captureDestination
        processTask = Task {
            // 1. Identity is no longer required for the upload itself (the
            // Mistral STT call is keyed by the bearer-token in
            // `WatchIdentityResolver.getSTTAPIKey()`). User-id resolution is
            // still wired up at app launch for cross-device continuity, but
            // we deliberately don't gate the recording flow on it here —
            // missing identity surfaces in the API-key check instead.

            // 2. Compress audio (48kHz → 16kHz mono AAC, ~4-5x smaller).
            let originalData: Data
            do {
                originalData = try Data(contentsOf: fileURL)
            } catch {
                // xcstrings
                state = .error(message: String(localized: "Could not read recording.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                WatchRecordingCoordinator.shared.isRecordingFlowActive = false
                return
            }

            // Too-short floor: a header-only husk (double-tap mis-stop, an
            // interruption edge) would run the compression-failure cascade
            // plus a billed STT round-trip just to come back as "no speech" —
            // an error that blames the user's voice. Bail BEFORE compression
            // as a silent discard. Sits here (not only in `stopRecording`'s
            // grace window) so it also covers `retry()` re-runs and the
            // iPhone-relay branch below, which would otherwise enqueue the
            // husk durably.
            if WatchCaptureGuard.isTooShortCapture(byteCount: originalData.count) {
                WatchLog.note(.capture, "capture.tooShort", ["turn": turnTag, "via": "bytes", "bytes": originalData.count])
                // Same discard semantics as the grace window (see
                // `stopRecording`): the file is removed and the machine resets
                // to `.idle` without an error banner.
                discardTooShortCapture()
                return
            }

            let compressionResult = await AudioCompressor.compress(originalData)
            let audioData = compressionResult.data
            let audioFormat = compressionResult.format

            #if DEBUG
            let ratio = Int(compressionResult.compressionRatio * 100)
            print("[Watch] Compression: \(compressionResult.originalSizeBytes) → \(compressionResult.compressedSizeBytes) bytes (\(ratio)%) in \(compressionResult.compressionTimeMs)ms")
            #endif

            // Cache for potential background fallback
            compressedAudioData = audioData
            compressedAudioFormat = audioFormat

            // Cancel-supersede: bail before ANY dispatch when the user
            // cancelled during compression — covers both branches below
            // (a cancelled turn must neither upload nor enqueue durably;
            // `cancelRecording()` already removed the audio file).
            guard generation == captureGeneration else { return }

            // Fresh-process race guard: no envelope has EVER been applied this
            // process AND the iPhone is reachable → pull current settings with a
            // short budget before resolving the provider, else a record fired
            // seconds after install resolves the apple-on-device default while the
            // real config sits in the lazy transferUserInfo queue. Reads
            // WCSession.default.isReachable directly — the published mirror updates
            // asynchronously. On timeout we proceed with current state; the iPhone
            // relay self-heals a stale nil-provider request anyway.
            //
            // The record-start prefetch (see `_startRecording`) already kicked the
            // same coalesced pull, so by here the round-trip has usually applied
            // and this guard is skipped (lastEnvelopeTimestamp > 0). This await is
            // the short remainder for the rare case the prefetch is still in
            // flight — a reachable sendMessage round-trip is sub-second, so 1.5 s
            // is a generous cap that closes the stale cloud-direct window without
            // charging a full 2.5 s to the user.
            if WatchSettingsReader.shared.lastEnvelopeTimestamp == 0, WCSession.default.isReachable {
                _ = await WatchSessionManager.shared.pullSettingsFromPhone(maxWait: 1.5)
            }

            // Resolve the active STT provider from settings. iPhone broadcasts
            // the active preset via WCSession envelope; we look up the matching
            // registry entry (falls back to Mistral Voxtral on unknown ID).
            let activePresetID = WatchSettingsReader.shared.activePresetID
            let provider = STTProvider.lookup(id: activePresetID)

            // iPhone-relay branch. Two provider
            // families MUST transcribe on iPhone, never on the wrist:
            //   1. Apple on-device (`apple-on-device`) — watchOS has no Speech
            //      framework, so the Watch ships the compressed .m4a to iPhone.
            //   2. The BYO custom OpenAI-compatible endpoint
            //      (`dynamicEndpointKey != nil`) — the Watch has no Tailscale,
            //      and the iPhone alone holds the base URL, cert pin, and long
            //      timeout. Transcribing it directly here is impossible AND a
            //      PRIVACY BUG: `STTProvider.lookup` falls back to Mistral on a
            //      provider the Watch can't reach, which would ship the user's
            //      audio + Mistral key to Mistral instead of their own server.
            // Declarative predicate (mirrors iPhone's `dynamicEndpointKey`
            // dispatch) rather than a second scattered `id ==` check.
            //
            // The compressed audio path mirrors the cloud-upload branch's bytes
            // (so iPhone receives the same content the user heard back in QA) —
            // but we write the bytes out as a separate file because
            // `AppleSpeechRelayCoordinator.relay` consumes a URL and the existing
            // `fileURL` is the unprocessed recorder output. When compression
            // FAILED (`didCompress == false` — the compressor fell back to the
            // original bytes), the on-disk recorder file already IS those
            // bytes, so we reuse `fileURL` directly.
            //
            // WORK forces the relay whatever the provider is, because the
            // relay is not just how the wrist transcribes — it is how the
            // BYTES reach the iPhone, and the iPhone is what publishes the
            // recording to the desk. A Work capture transcribed on this watch
            // would leave the audio here with nowhere to go: the wrist mounts
            // no payload store, so it cannot write a recording to the desk
            // itself.
            let needsiPhoneRelay = destination == .work
                || activePresetID == "apple-on-device"
                || provider.dynamicEndpointKey != nil
            if needsiPhoneRelay {
                let relayURL: URL
                if compressionResult.didCompress {
                    // Write compressed bytes to a fresh temp file so the
                    // pending-queue / coordinator can own its own URL.
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("apple-relay-out-\(UUID().uuidString)")
                        .appendingPathExtension("m4a")
                    do {
                        try audioData.write(to: url)
                        relayURL = url
                    } catch {
                        // xcstrings
                        state = .error(message: String(localized: "Could not prepare recording for iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                        WatchRecordingCoordinator.shared.isRecordingFlowActive = false
                        return
                    }
                } else {
                    relayURL = fileURL
                }
                // Stamp the provider ID only for the BYO custom endpoint so the
                // iPhone routes to `STTClient.transcribe(provider:)`; the Apple
                // path passes nil (nil now means the iPhone transcribes with ITS
                // current active provider — the settings authority; for an
                // Apple-active user that is Apple on-device, unchanged).
                let relayProviderID = provider.dynamicEndpointKey != nil ? provider.id : nil
                // Deliberately UNSTRUCTURED: the relay path is enqueue-first
                // durable, and a later `cancelRecording()` (which cancels the
                // stored `processTask`) must NOT propagate into the relay
                // await — a cancellation surfacing as an error there would
                // claim-and-remove the queued entry, killing the deferred
                // delivery the queue exists to guarantee.
                Task {
                    await runRelay(
                        audioFileURL: relayURL,
                        originalFileURL: fileURL,
                        providerID: relayProviderID,
                        destination: destination
                    )
                }
                return
            }

            let request = WatchSTTRequest(
                audioData: audioData,
                audioFormat: audioFormat,
                language: WatchSettingsReader.shared.preferredLanguage,
                provider: provider,
                customModel: WatchSettingsReader.shared.activeCustomModel
            )
            await runSTTUpload(request: request, audioFileURL: fileURL, provider: provider, generation: generation)
        }
    }

    /// iPhone-relay path (claim-token, enqueue-first). Mints the requestID,
    /// persists the entry — with the audio MOVED into the queue-owned
    /// App-Group directory — BEFORE the first delivery attempt, then ships it
    /// via `AppleSpeechRelayCoordinator` (Apple on-device when
    /// `providerID == nil`, the BYO custom endpoint otherwise).
    ///
    /// Why enqueue-first: the old flow only enqueued AFTER the 30 s timeout,
    /// so a process death (wrist drop → suspend → jetsam) inside that window
    /// stranded the audio in purgeable tmp with no queue entry — the ask
    /// silently died. Now durability precedes the first byte leaving the
    /// Watch, and EVERY terminal transition is claim-gated so a live success
    /// and a late `reconcile` can never both dispatch the same turn.
    ///
    /// Timeout (`.sttProviderUnreachable`) is no longer a failure, just a UX
    /// deferral: the entry is already queued, the reply reconciles whenever
    /// it lands, and the toast (provenance-tagged via
    /// `lastErrorIsRelayDeferral`) auto-clears at that point.
    ///
    /// Internal (not private) + routed through the `relayTranscribe` seam so the
    /// cancel-supersede contract is unit-testable (`WatchCaptureGuardTests`).
    func runRelay(
        audioFileURL: URL,
        originalFileURL: URL,
        providerID: String?,
        destination: WatchCaptureDestination = .chat
    ) async {
        let language = WatchSettingsReader.shared.preferredLanguage
        // Cancel-supersede token, re-checked once the reply await returns. This
        // Task is detached from `processTask` on purpose (a wrist-drop must not
        // kill a relay), so the generation is the ONLY thing that tells a live
        // reply apart from one the user already cancelled.
        let generation = captureGeneration

        // Claim token — the ONE id every delivery attempt / retry / late
        // reply for this capture correlates on (the iPhone dedups by it).
        let requestID = UUID().uuidString

        // ENQUEUE-FIRST. The queue takes SOLE ownership of the audio: if the
        // relay clip is a fresh compressed copy, the original recorder file
        // is now redundant — drop it (retain exactly ONE copy, the queued
        // one), and clear our handle either way. `enqueue` MOVES the clip
        // into the queue-owned directory, so we must relay from the URL it
        // returns, not the tmp one we passed in.
        if audioFileURL != originalFileURL {
            try? FileManager.default.removeItem(at: originalFileURL)
        }
        recordingFileURL = nil
        let queuedAudioURL = AppleRelayPendingQueue.shared.enqueue(
            requestID: requestID,
            audioFileURL: audioFileURL,
            language: language,
            providerID: providerID,
            conversationID: pendingConversationID,
            // The gateway the person PICKED, for the case that has no
            // conversation to pin: an Ask chooser row starts a `.new` draft, so
            // the pin is nil and the pick lives only in the one-shot Ask hint —
            // which the deferred settlement is forbidden to consume. Persisting
            // it here is what keeps words addressed to one gateway from being
            // delivered to another (or appended to a thread on it) when the
            // relay defers. Peeked, never consumed: the LIVE hop still owns the
            // hint. Chat only — a Work capture cleared the hint on the way in
            // and reaches no gateway at all.
            backendRef: destination == .chat
                ? WatchSettingsReader.shared.peekPendingInAppNewConversationBackend()
                : nil,
            // PERSISTED, not remembered: the reply that settles this entry may
            // land in a process that never saw the capture, and only this field
            // can tell that process the capture must not reach a gateway.
            destination: destination
        )
        // Publish the id BEFORE the first byte leaves, so a cancel landing at
        // any point from here on can claim the entry out from under the relay.
        pendingRelayRequestID = requestID
        // A Work capture's screen outlives this leg (a deferral settles minutes
        // later, from the queue, naming this token), so the token is what binds
        // that settlement back to the capture the person is looking at.
        if destination == .work { workRelayRequestID = requestID }

        do {
            let reply = try await relayTranscribe(requestID, queuedAudioURL, language, providerID, destination)
            if bailIfCancelledRelay(generation: generation) { return }
            // The live relay leg is over: every branch below either claims the
            // entry itself or (deferral) deliberately hands it to the queue for
            // a later drain. Either way a subsequent cancel must NOT claim this
            // id — that cancel belongs to whatever capture comes next, and a
            // deferred turn is not its to destroy.
            pendingRelayRequestID = nil
            // STT success — CLAIM before dispatching (exactly-once). The
            // claim removes the entry + deletes the queued audio + cancels
            // any outstanding transfer. Claim-nil ⇒ superseded: a late-reply
            // `reconcile` already claimed + dispatched this very turn (e.g.
            // the timeout fired, the reply reconciled, and a drain re-fire's
            // continuation ALSO got the cached verdict) — reset silently, the
            // other path's hop is the one that counts.
            // ONE settlement rule for the live leg and the deferred ones alike
            // (`AppleRelayPendingQueue.settleSuccess` supplies the same closures
            // for a queued entry): the destination decides, the claim happens
            // inside it, and the Work arms cannot reach the converse hop
            // because the hop is only ever the CHAT closure's body.
            let result = await AppleRelayPendingQueue.applySettledSuccess(
                destination: destination,
                reply: reply,
                claim: { AppleRelayPendingQueue.shared.claimEntry(requestID: requestID) != nil },
                completeChat: { text in
                    compressedAudioData = nil
                    compressedAudioFormat = nil
                    WatchRecordingCoordinator.shared.isRecordingFlowActive = false
                    await startConverseHop(transcript: text)
                },
                writeWorkWords: { text in
                    await AppleRelayPendingQueue.shared.writeWorkWords(
                        text,
                        requestID: requestID,
                        createdAt: Date()
                    )
                },
                finishWork: { settlement in
                    guard let outcome = WatchWorkCaptureOutcome.forSettlement(settlement) else { return }
                    finishWorkCapture(outcome)
                }
            )
            switch result {
            case .applied:
                break
            case .superseded:
                // A late `reconcile` already claimed and settled this very turn
                // — reset silently; the other path's outcome is the one that
                // counts.
                retireSupersededRelay(destination: destination)
            case .workWordsUnwritten:
                // The words could not be written, so the entry — and the
                // recording — stay queued. Say that rather than claiming a save
                // that did not happen; the next drain tries again.
                surfaceRelayVerdict(
                    Self.workNoteUnwrittenMessage,
                    destination: destination,
                    deferred: false
                )
            case .destinationContradicted:
                // The reply says the desk holds this capture and the lane says
                // gateway. Nothing was claimed, so the entry and the recording
                // are both still here — which is exactly what the deferral line
                // already describes, and it is the only sentence that asserts
                // neither half of the disagreement. The fault itself goes to the
                // log, where it can be acted on.
                WatchLog.error(.stt, "stt.relay.destinationMismatch", [
                    "turn": turnTag,
                    "entry": destination.rawValue
                ])
                // xcstrings: relay-convergence fix
                surfaceRelayVerdict(
                    String(localized: "Sent to iPhone. Your transcript will arrive when it reconnects.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                    destination: destination,
                    deferred: true
                )
            }
        } catch {
            if bailIfCancelledRelay(generation: generation) { return }
            pendingRelayRequestID = nil
            // WORK, ANY FAILURE — the entry stays queued, and nothing below runs.
            //
            // Every arm under this one ends by CLAIMING, and a claim deletes the
            // queued recording. For a chat ask that is the right trade: the
            // audio was only ever a means to a transcript the iPhone has now
            // refused to produce. For Work the audio IS the capture, and until
            // the iPhone answers `result.work == true` (or its words reach the
            // desk on the words-only path) this queue holds the ONLY copy — so
            // no failed attempt earns it, retryable or terminal. The two cases
            // that make this concrete: a current iPhone whose desk write fails
            // replies a retryable code precisely so the wrist keeps the clip
            // (`AppleSpeechRelayCoordinator.workPublicationFailure`), and an
            // iPhone predating Work has no Work branch at all — it publishes
            // nothing, deletes its temp file and can answer a terminal code,
            // which must not take the wrist's copy down with it.
            //
            // The line is the deferral, not a failure: what is true for the
            // person is that their recording is safe on this watch and will
            // reach Work when the iPhone can take it. `leavesEntryQueued(after:
            // destination:)` states the same rule for the queue's own two paths.
            if destination == .work {
                WatchLog.note(.stt, "stt.relay.work.requeued", [
                    "turn": turnTag,
                    "code": (error as? AppError)?.errorCode ?? -1
                ])
                finishWorkCapture(.deferredToPhone)
                return
            }
            // `AppError` has associated values, so Equatable is not
            // synthesized — `if case` is the canonical pattern match.
            if let appError = error as? AppError,
               case .sttProviderUnreachable = appError {
                // Reply-wait timeout. The entry is ALREADY queued (enqueue-
                // first) — do NOT enqueue again. Surface the deferral toast
                // and tag its provenance so the queue's drain/reconcile may
                // auto-clear it when the transcript lands (flag assignment
                // must FOLLOW the state assignment — `state.didSet` clears
                // the flag on every transition).
                // xcstrings: relay-convergence fix
                surfaceRelayVerdict(
                    String(localized: "Sent to iPhone. Your transcript will arrive when it reconnects.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                    destination: destination,
                    deferred: true
                )
                return
            }
            if let appError = error as? AppError,
               case .sttKeyUnreadable = appError {
                // The iPhone could not READ its voice key — typically because
                // its Keychain has not been unlocked since a reboot, which is
                // the case the code exists for. A DEFERRAL, on exactly the terms
                // the timeout above takes, and NOT the "other AppError" arm
                // below: that arm claims the entry, which deletes the queued
                // audio, and this capture is one an unlock makes succeed. So the
                // entry stays queued for a later drain, the phone-side verdict
                // was never cached (75 is retryable, and
                // `AppleSpeechRelayCoordinator.shouldCacheVerdict` memoizes
                // settled verdicts only), and the words the user spoke on this
                // wrist survive the refusal (I3, I6).
                //
                // Tagged as a deferral for the same reason the timeout is: when
                // the drain finally lands the transcript, the toast's promise —
                // that the transcript will arrive — has been kept, so it must
                // not linger.
                //
                // The RELAY leg takes its own sentence rather than
                // `terminalSTTMessage`'s. That arm renders code 75's shared copy,
                // which says "this device" — true on the upload leg, where the
                // slot that could not be read is this watch's own, and false
                // here: the Keychain that blacked out is the iPHONE's, and this
                // watch is unlocked because the user just recorded on it. A
                // wrist told to unlock the device it is wearing does the one
                // thing that cannot help. This toast is also the ONLY sentence
                // this failure ever shows: the entry stays queued, and a re-fire
                // that blacks out again leaves it queued SILENTLY
                // (`AppleRelayPendingQueue.leavesEntryQueued`) — no second
                // notification, so no second chance to name the right device.
                surfaceRelayVerdict(
                    Self.relayKeyUnreadableMessage,
                    destination: destination,
                    deferred: true
                )
                return
            }
            if let appError = error as? AppError,
               case .appleSpeechModelNotInstalled = appError {
                // iPhone responded but the model isn't installed — no point
                // keeping the entry queued (the next attempt fails the same
                // way until the user installs the model on iPhone). Claim
                // first: claim-nil ⇒ a racing reconcile already surfaced this
                // verdict → silent reset.
                guard AppleRelayPendingQueue.shared.claimEntry(requestID: requestID) != nil else {
                    retireSupersededRelay(destination: destination)
                    return
                }
                // xcstrings: stt-dictation-default
                surfaceRelayVerdict(
                    String(localized: "On-device voice isn't ready on your iPhone yet. Open Conduck there to set it up.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                    destination: destination,
                    deferred: false
                )
                return
            }
            // Other AppError (or unknown) — permanent for this capture. Claim
            // first (same exactly-once rule as above), then surface.
            guard AppleRelayPendingQueue.shared.claimEntry(requestID: requestID) != nil else {
                retireSupersededRelay(destination: destination)
                return
            }
            WatchLog.error(.stt, "stt.prep.failed", ["turn": turnTag, "code": (error as? AppError)?.errorCode ?? -1])
            surfaceRelayVerdict(
                terminalSTTMessage(for: error as? AppError),
                destination: destination,
                deferred: false
            )
        }
    }

    /// Land a relay verdict on the lane that owns the capture.
    ///
    /// CHAT keeps the state machine's `.error` — the wrist's one error surface,
    /// with its Retry affordance and the deferral provenance flag the queue's
    /// drain reads. WORK has no error state of its own and must not borrow
    /// Chat's: a `.waiting`/`.error` machine refuses the next capture, and a
    /// Work capture that timed out has nothing pending for the machine to hold
    /// — its recording is durably queued and settles on its own. So the same
    /// sentence becomes the capture's terminal line and the machine goes idle.
    ///
    /// `deferred` says the entry is STILL QUEUED and will be re-fired. On Chat
    /// it tags the toast's provenance (`lastErrorIsRelayDeferral`, which the
    /// drain and the late reconcile use to decide they may auto-clear it); on
    /// Work it selects the outcome that promises delivery rather than one that
    /// reports a failure, because nothing failed — the phone just is not here.
    private func surfaceRelayVerdict(
        _ message: String,
        destination: WatchCaptureDestination,
        deferred: Bool
    ) {
        switch destination {
        case .chat:
            compressedAudioData = nil
            compressedAudioFormat = nil
            state = .error(message: message)
            // AFTER the state write: `state.didSet` clears the flag on every
            // transition, so setting it first would erase it.
            if deferred { lastErrorIsRelayDeferral = true }
            WatchRecordingCoordinator.shared.isRecordingFlowActive = false
        case .work:
            finishWorkCapture(deferred ? .deferredToPhone : .refused(reason: message))
        }
    }

    /// Reset after a verdict a RACING path already claimed and settled. The
    /// winner owns the turn now, so this one leaves no trace: no banner over
    /// someone else's outcome, and nothing latched that could stamp the
    /// winner's mint with this turn's request.
    private func retireSupersededRelay(destination: WatchCaptureDestination) {
        compressedAudioData = nil
        compressedAudioFormat = nil
        WatchRecordingCoordinator.shared.isRecordingFlowActive = false
        clearInFlight()
        captureDestination = .chat
        state = .idle
        recordingTime = 0
        // The discard counter is a CHAT concern: it exists to pop a `.new`
        // draft shell that will now never see a mint. Work mounts no draft, and
        // bumping it here would pop an unrelated thread.
        if destination == .chat { captureDiscardCount += 1 }
    }

    /// The line for a Work capture whose words could not be written to the desk
    /// after an iPhone build that predates Work answered with a transcript and
    /// no recording.
    ///
    /// It promises nothing about WHEN, because the honest answer depends on the
    /// phone: the entry stays queued and is re-fired, and an updated iPhone
    /// settles it properly on the next attempt. What the sentence can promise
    /// is the part that matters — the capture is still here, on this watch.
    private static var workNoteUnwrittenMessage: String {
        String(
            localized: "watch.work.noteUnwritten",
            defaultValue: "Couldn’t add that to Work yet. It’s still on your watch."
        , bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }

    /// The RELAY leg's Keychain-blackout sentence — the wrist form, naming the
    /// iPHONE.
    ///
    /// The relay leg reaches a 75 that `AppleSpeechRelayCoordinator` raised
    /// about the iPhone's own Keychain and shipped back as a bare code. Code
    /// 75's shared copy says "this device", which on this surface reads as the
    /// watch — a device the user has just recorded on, so it is unlocked and
    /// unlocking it again does nothing. Naming the iPhone twice rather than
    /// leaning on a pronoun is deliberate: the sentence is read on a wrist, at a
    /// glance, and "unlock it" beside two devices is ambiguous exactly where it
    /// must not be.
    ///
    /// It ends on the same promise the reply-wait timeout above it makes ("your
    /// transcript will arrive") rather than on "try again", because this arm is
    /// a DEFERRAL: the queue entry is never claimed, so a later drain re-fires
    /// the same capture and re-recording would only duplicate it. Compact, like
    /// `WatchNetworkFailureCopy`'s certificate forms and for the same reason —
    /// the remedy lives on a screen this one cannot reach.
    // xcstrings
    private static var relayKeyUnreadableMessage: String {
        String(localized: "Your iPhone couldn't read its STT API key. Unlock your iPhone and your transcript will arrive.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }

    /// Copy for a TERMINAL STT failure surfaced on the wrist: the three
    /// certificate verdicts in their compact wrist form, everything else its own
    /// `descriptionWithRecovery`.
    ///
    /// `errorDescription` is the CAUSE half only, and on a certificate refusal
    /// the half that matters is the other one: a mismatch reaches the wrist
    /// stripped of "the connection may be intercepted", and an unpinnable key
    /// reads as a broken certificate when this device trusted the chain and only
    /// the fingerprint check couldn't run. The compact forms keep the
    /// load-bearing sentence and hand the remedy to the phone, which is the only
    /// screen that can act on it. They are the SAME strings the converse lane on
    /// this device renders through `WatchNetworkFailureCopy` — one cause, one
    /// wording, or the two lanes drift apart.
    ///
    /// Both STT legs reach this: the relay leg carries a verdict the iPhone
    /// reached on a custom voice endpoint (`AppleSpeechRelayCoordinator` rebuilds
    /// it from the relayed `errorCode`), the upload leg one this watch reached
    /// itself — from the foreground client, or from the background uploader's
    /// pre-task refusals when the hand-off in `fallbackSTTToBackgroundUpload`
    /// throws. Only the STT lane's cases appear — the converse hop is
    /// non-throwing and funnels its own failures through `WatchAudioUploader`.
    ///
    /// "Terminal" describes the ATTEMPT, not the capture: `.sttKeyUnreadable`
    /// reaches this banner with the words still saved as the on-disk capture
    /// (`canRetry` true), because 75 is retryable and never reaches the
    /// capture-deleting arm in `runSTTUpload`. The banner does not SAY the
    /// recording is saved — code 75's shared copy makes no such promise, since
    /// the surfaces that raise it cannot all verify it — the live Retry
    /// affordance is what tells the user here.
    ///
    /// Its `.sttKeyUnreadable` arm serves the UPLOAD leg only — a relay blackout
    /// returns earlier in `runRelay`, through `relayKeyUnreadableMessage`,
    /// because the Keychain that could not answer there belongs to the iPhone
    /// while "this device" in the shared copy means this watch. That is a claim
    /// about THIS funnel and not about every 75 sentence the relay leg can
    /// produce: a queued relay's other channel is
    /// `AppleRelayPendingQueue.notificationBody(for:fallback:)`, which carries
    /// its own 75 arm for the same wrong-device reason — and doubly so, since
    /// that body also mirrors to the paired iPhone's lock screen. Every other
    /// verdict still reaches this funnel from both legs.
    ///
    /// The two pinned forms say "your gateway" while a custom voice endpoint is a
    /// different server, the same trade the wheel takes: naming the wrong server
    /// costs the user one glance, while the alternative drops the interception
    /// warning entirely.
    private func terminalSTTMessage(for error: AppError?) -> String {
        switch error {
        case .some(.sttCustomCertUntrusted):
            return CertificateTrustCopy.untrustedRefusalCompact
        case .some(.sttCustomCertMismatch):
            return WatchNetworkFailureCopy.certificatePinMismatchMessage
        case .some(.sttCustomCertKeyUnpinnable):
            return WatchNetworkFailureCopy.certificateKeyUnpinnableMessage
        case .some(.sttKeyUnreadable):
            // The CAUSE LINE ONLY — the one case whose `errorDescription`
            // already carries its own remedy ("unlock it and try again"), so
            // `descriptionWithRecovery` would tell this wrist to unlock twice.
            // The dropped half also names the wrong device: it says "open
            // Conduck", and on this surface Conduck is what the user is looking
            // at. What survives is the sentence that matters here — the key
            // could not be READ — and "this device" inside it is correct on this
            // leg, where the slot that blacked out is this watch's own.
            return AppError.sttKeyUnreadable.errorDescription ?? ""
        default:
            // CAUSE AND REMEDY, not the cause alone. The reachable set here is
            // mostly TERMINAL (`.sttAuthFailed`, `.sttMissingAPIKey`,
            // `.sttQuotaExceeded`, `.sttCustomEndpointNotConfigured`,
            // `.sttDecodingFailure`, `.appleSpeechModelNotInstalled`), and for
            // every one of those the sentence the user can act on lives in
            // `recoverySuggestion` — `errorDescription` alone told the wrist
            // what broke and nothing about fixing it. `descriptionWithRecovery`
            // is also the safe half of the same trade: it DROPS the generic
            // "Try again.", so a terminal STT refusal never picks up a retry
            // invitation on the way to this banner. The nil arm keeps its own
            // retry wording because a nil `AppError` is an unclassified failure,
            // where re-recording genuinely can succeed.
            // xcstrings
            return error?.descriptionWithRecovery()
                ?? String(localized: "Could not send recording. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }

    /// True when the capture that owns this relay leg was superseded while the
    /// reply was in flight. On THIS path that means exactly one thing — a
    /// `cancelRecording()` (the overlay X, the composer's in-flight cancel): the
    /// `.uploading` watchdog is armed only by `fallbackSTTToBackgroundUpload`
    /// (the cloud leg), so it can never bump the generation under a relay. The
    /// cancel has therefore already claimed + removed the queue entry (deleting
    /// the queued audio) and reset the machine, so the late reply must vanish
    /// without a trace: no conversation minted, and NO error banner over the
    /// user's own cancel (same posture as `bailStaleArm`).
    private func bailIfCancelledRelay(generation: Int) -> Bool {
        guard generation != captureGeneration else { return false }
        pendingRelayRequestID = nil
        compressedAudioData = nil
        compressedAudioFormat = nil
        WatchLog.note(.stt, "relay.staleCancel", ["turn": turnTag])
        return true
    }

    /// Foreground upload path. On any error, falls back to the background
    /// URLSession uploader so the system daemon can finish the upload even
    /// if the app suspends (user drops wrist).
    ///
    /// `generation` is the capture-supersede token captured at
    /// `processRecording` — BOTH exits re-check it after the await, so a
    /// cancelled turn's late transcript is dropped (and never takes the
    /// background fallback, which would resurrect it). Internal (not private)
    /// + routed through the `sttUpload` seam so the cancel-supersede contract
    /// is unit-testable (`WatchCaptureGuardTests`).
    func runSTTUpload(request: WatchSTTRequest, audioFileURL: URL, provider: STTProvider, generation: Int) async {
        do {
            let sentAt = Date()
            let response = try await sttUpload(request, provider)
            // Cancel-supersede: `cancelRecording()` ran while the upload was
            // in flight — drop the transcript. The pins/hint it would route
            // by are already cleared, so chaining would mint (or land) the
            // turn in a conversation the user never chose.
            guard generation == captureGeneration else {
                WatchLog.note(.stt, "stt.dropped", ["reason": "superseded", "provider": provider.id])
                // Privacy belt: cancel already removed the file; cover the narrow
                // interleave where our handle cleared first.
                try? FileManager.default.removeItem(at: audioFileURL)
                return
            }
            let text = response.text

            // Foreground STT succeeded — clean up the captured audio file here.
            // (Background fallback hands cleanup off to the uploader delegate
            // so we DON'T `cleanupRecordingFile()` on the fallback branch.)
            cleanupRecordingFile()
            compressedAudioData = nil
            compressedAudioFormat = nil
            WatchRecordingCoordinator.shared.isRecordingFlowActive = false

            // Privacy: never log the transcript itself (docs/ai-context/spec.md).
            // Char count + provider + upload latency is enough to diagnose
            // without leaking content.
            WatchLog.note(.stt, "stt.decoded", [
                "turn": turnTag,
                "provider": provider.id,
                "chars": text.count,
                "bytes": request.audioData.count,
                "ms": Int(Date().timeIntervalSince(sentAt) * 1000)
            ])

            // Chain the agent hop (always background).
            await startConverseHop(transcript: text)

        } catch {
            // Cancel-supersede: the thrown error here is usually the
            // cancellation itself (`processTask.cancel()` aborts the
            // URLSession call). A superseded turn must NEVER take the
            // background fallback — the daemon would finish the upload and
            // resurrect the cancelled turn.
            guard generation == captureGeneration else {
                WatchLog.note(.stt, "stt.dropped", ["reason": "superseded", "provider": provider.id])
                try? FileManager.default.removeItem(at: audioFileURL)
                return
            }
            let appError = error as? AppError
            // A NON-retryable error (no speech, auth failure, bad audio, …) will
            // not succeed on a background re-upload of the SAME audio — surface
            // it directly instead of a pointless second round-trip. Only
            // retryable transport errors fall back to the background daemon
            // (covers a wrist-drop / app-suspend mid-upload). With the unified
            // empty-transcript guard, a 200-empty now arrives here as
            // `.noSpeechDetected` and is surfaced, not silently dropped.
            if let appError, !appError.isRetryable {
                WatchLog.error(.stt, "stt.terminal", ["turn": turnTag, "code": appError.errorCode])
                cleanupRecordingFile()
                compressedAudioData = nil
                compressedAudioFormat = nil
                // Mirror handleBackgroundFailure: clear in-flight markers + the
                // bound-thread pin BEFORE surfacing .error, so a stale pin can't
                // scope this STT error's banner to an unrelated thread and the
                // next capture starts clean. (Deferred Apple-relay entries drain
                // at the idle edge via dismissError — not here, where the
                // .error state makes a drain a no-op.)
                clearInFlight()
                state = .error(message: terminalSTTMessage(for: appError))
                WatchRecordingCoordinator.shared.isRecordingFlowActive = false
                return
            }

            WatchLog.note(.stt, "stt.fallback", ["turn": turnTag, "code": appError?.errorCode.description ?? "transport"])
            fallbackSTTToBackgroundUpload(request: request, audioFileURL: audioFileURL, provider: provider, generation: generation)
        }
    }

    /// Fall back to background URLSession when foreground STT upload fails.
    /// Cleanup of `audioFileURL` is OWNED by `WatchAudioUploader`'s
    /// `didCompleteWithError` delegate (privacy mandate) — DO NOT call
    /// `cleanupRecordingFile()` on this branch, or the background daemon
    /// will resume and find an empty file. `generation` rides along so the
    /// delegate can drop a transcript whose capture was cancelled meanwhile.
    private func fallbackSTTToBackgroundUpload(request: WatchSTTRequest, audioFileURL: URL, provider: STTProvider, generation: Int) {
        do {
            try WatchAudioUploader.shared.uploadSTT(request: request, audioFileURL: audioFileURL, provider: provider, generation: generation)
            // Hand the file off to the background uploader; clear our handle
            // without deleting so the daemon can read it. STT is now in flight
            // in the background — the converse hop chains from the background
            // STT delegate (`WatchAudioUploader.handleSTTCompletion`) once the
            // transcript lands, possibly after suspend+relaunch. Stay in
            // `.uploading` (no `.done`, no auto-dismiss) so the user sees the
            // pipeline is still working.
            recordingFileURL = nil
            state = .uploading
            // Live-app stall guard: the background session now carries a real
            // resource timeout, but `.uploading` is in-memory-only (it does
            // not survive relaunch, and the 600 s stale-guard covers only the
            // persisted `.waiting` marker) — arm a watchdog so a wedged
            // daemon can't park the spinner forever while the app stays live.
            armUploadingWatchdog()
            compressedAudioData = nil
            compressedAudioFormat = nil
            WatchRecordingCoordinator.shared.isRecordingFlowActive = false
        } catch {
            // The hand-off itself failed, so no task exists and nothing will
            // delete `recordingFileURL` — which is exactly right: the capture
            // stays on disk and `canRetry` stays true, so the user's words
            // survive this refusal (I6).
            //
            // A TYPED throw gets its own sentence rather than the generic one.
            // The reachable set here is the uploader's own pre-task refusals —
            // a key slot that is empty (23) or unreadable (75), a provider with
            // no JSON body factory, an `.inProcess` provider that can't run on
            // this watch — and for a Keychain blackout in particular the generic
            // "please try again" invites the retry that will fail identically,
            // while code 75's own copy names the unlock that actually fixes it.
            // `terminalSTTMessage` is the same funnel the sibling refusal in
            // `runSTTUpload` uses, so one cause reads one way on this wrist. An
            // untyped throw (a temp-file write) keeps the generic line.
            WatchLog.error(.stt, "stt.fallback.failed", ["turn": turnTag, "code": (error as NSError).code])
            if let appError = error as? AppError {
                state = .error(message: terminalSTTMessage(for: appError))
            } else {
                // xcstrings
                state = .error(message: String(localized: "Could not send recording. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            }
            WatchRecordingCoordinator.shared.isRecordingFlowActive = false
        }
    }

    /// Arm the live-app `.uploading` watchdog. Budget = the STT session's
    /// resource timeout + slack, so the session's own timeout normally fires
    /// first and lands in the failure funnel via the delegate — this only
    /// catches the wedged-daemon case where it never does. On expiry it
    /// mirrors `handleBackgroundFailure` semantics (retryable error, live
    /// machine unstuck) and deletes NOTHING: audio-file cleanup is owned by
    /// the uploader's `didCompleteWithError` (privacy mandate), which may still
    /// arrive for the wedged task. Expiry ALSO bumps `captureGeneration`:
    /// this turn is declared dead the moment the user is told it failed, so
    /// the wedged task's late completion (success OR failure) must fall to
    /// the uploader's supersede gates instead of resurrecting a transcript
    /// the user has already re-recorded. Disarmed centrally in `state.didSet`
    /// on any transition away from `.uploading`.
    private func armUploadingWatchdog() {
        uploadingWatchdogTask?.cancel()
        uploadingWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(WatchAudioUploader.sttResourceTimeout + 30))
            guard let self, !Task.isCancelled else { return }
            guard self.state == .uploading else { return }
            WatchLog.error(.stt, "stt.bg.watchdog", ["turn": self.turnTag])
            self.captureGeneration += 1
            // xcstrings (existing key — same copy the delegate surfaces)
            self.handleBackgroundFailure(
                String(localized: "Recording could not be sent. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                conversationID: nil
            )
        }
    }

    // MARK: - Agent Hop

    /// Reserve the same busy slot as a live capture before suspending. The
    /// reviewed task is the only permitted source of history. Never consult
    /// the ordinary capture pointer, a default gateway or a deferred transcript.
    func sendCoordinatorDraft(
        _ text: String,
        to recipient: CoordinatorVoiceOption,
        resuming task: CoordinatorTaskRef? = nil,
        fromComposer: Bool = false,
        settings supplied: WatchSettingsReader? = nil,
        enqueue: @MainActor (CoordinatorWatchAction.Delivery) async throws -> Void = { try await $0.enqueue() }
    ) async throws -> UUID {
        try Task.checkCancellation()
        let settings = supplied ?? .shared
        let draft = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty, state == .idle, !canRetry, inFlightConversationID == nil,
              settings.peekPendingInAppNewConversationBackend() == nil,
              loadInFlight() == nil, settings.coordinatorConfig(for: recipient) != nil
        else { throw AppError.remoteAgentNotConfigured }

        let request = UUID()
        let group = ConversationRecord.coordinatorHomeID
        let conversation = task?.conversationID ?? UUID()
        let seal = CoordinatorTasks.seal(id: conversation, destination: recipient.destination)
        let startedAt = Date()
        AutoSpeakMailbox.shared.clear()
        captureDestination = .chat
        workCaptureOutcome = nil
        captureRequestID = request
        inFlightTurnID = request
        pendingPinStampsQuickPointer = false
        pendingTypedSend = fromComposer
        captureSource = fromComposer ? .composerText : .headless
        if task == nil { mintedConversationID = conversation }
        else { pendingConversationID = conversation }
        state = .waiting(startedAt: startedAt)
        var savedID: UUID?
        do {
            if let task {
                guard task.seal == seal,
                      await CoordinatorTasks.isCurrent(task, in: group, backend: recipient.ref, store: store)
                else { throw CoordinatorVoiceProblem.changed }
            } else {
                _ = try await store.createConversation(id: conversation, backend: recipient.ref,
                                                       coordinatorID: group, coordinatorSeal: seal)
            }
            guard !Task.isCancelled, captureRequestID == request,
                  settings.coordinatorConfig(for: recipient) != nil else { throw CoordinatorVoiceProblem.changed }
            let turn = try await store.appendMessage(
                role: "user", text: draft, conversationID: conversation,
                sourceDevice: fromComposer ? "watch-text" : "watch-voice", status: "sending",
                coordinatorGuard: .init(id: group, backend: recipient.ref, tailID: task?.tailID, seal: seal)
            )
            savedID = turn.id
            let lane = settings.remoteAgentFileLane(for: recipient.ref)
            let history = try await ConversationHistoryAssembler.assemble(
                conversationID: conversation, excludingUserMessageID: turn.id,
                excludingNewUserText: draft, boundRef: RemoteAgentRef(rawString: recipient.ref),
                dispatchFileLaneID: lane.laneID, store: store
            )
            let expectedHistory = task == nil ? history.turns.isEmpty : history.turns.last?.role == "assistant"
            guard expectedHistory else { throw AppError.remoteAgentNotConfigured }
            let delivery = CoordinatorWatchAction.Delivery(
                recipient: recipient, settings: settings, text: draft,
                conversationID: conversation, messageID: turn.id, task: task,
                history: history, fileLane: lane, inputMode: fromComposer ? .text : .voice, store: store,
                ownsTurn: { [weak self] in self?.captureRequestID == request }
            )
            guard await delivery.isCurrent() else { throw AppError.remoteAgentNotConfigured }
            persistInFlight(conversationID: conversation, startedAt: startedAt)
            try await enqueue(delivery)
            return conversation
        } catch {
            if let savedID {
                await store.markPendingUserTurn(messageID: savedID, to: "failed")
            } else if task == nil {
                try? await store.discardEmptyCoordinatorTask(id: conversation)
            }
            if captureRequestID == request {
                clearInFlight()
                state = .idle
                Task { await AppleRelayPendingQueue.shared.drain() }
            } else {
                forgetPersistedInFlight(forConversation: conversation)
            }
            if savedID == nil, case ConversationStore.CoordinatorStoreError.staleTask = error {
                throw CoordinatorVoiceProblem.changed
            }
            throw error
        }
    }

    /// Resolve-or-create the active conversation, append the user turn, build
    /// the client-owned history, and start the ALWAYS-background converse hop.
    /// Transitions to `.waiting(startedAt:)` (the "thinking…" state).
    ///
    /// Idempotent failure: if the gateway isn't configured, surface an error
    /// (the user re-taps). The user turn lands in the store BEFORE the upload so
    /// the store is authoritative even if the reply never arrives.
    ///
    /// `consumeAskHint` (default true — every live call site keeps today's
    /// behavior): false ONLY for the deferred-relay drain path, whose turn
    /// predates any pending in-app Ask hint — consuming (or clearing) the
    /// one-shot hint there would steal the gateway binding from the LIVE Ask
    /// it belongs to.
    /// `mintingInto` (default nil — every live call site keeps today's
    /// behavior): the gateway a DEFERRED turn was addressed to, which mints
    /// always-new against that ref rather than falling through the pointer /
    /// default arms. A live turn never sets it; its pick is still the one-shot
    /// hint.
    func startConverseHop(
        transcript: String,
        consumeAskHint: Bool = true,
        mintingInto backendRef: String? = nil
    ) async {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // Empty transcript — nothing to ask, and (per guardrail 1/2) NOTHING
            // was minted, so there is no orphan conversation to clean up. Just
            // reset to idle. Drop any pending in-app Ask hint (the headless entry
            // also clears it as a backstop); deferred turns
            // (`consumeAskHint == false`) leave a live Ask's hint alone.
            if consumeAskHint {
                WatchSettingsReader.shared.clearPendingInAppNewConversationBackend()
            }
            pendingConversationID = nil
            mintedConversationID = nil
            captureRequestID = nil
            pendingTypedSend = false
            captureSource = nil
            inFlightTurnID = nil
            state = .idle
            recordingTime = 0
            WatchRecordingCoordinator.shared.isRecordingFlowActive = false
            captureDiscardCount += 1
            // Idle edge — deferred relay entries may be waiting on exactly
            // this transition. Fire-and-forget; `drain()` self-gates on
            // `canAcceptDeferredDispatch` + guards re-entry.
            Task { @MainActor in
                await AppleRelayPendingQueue.shared.drain()
            }
            return
        }

        // The user turn once it is durable, so the `catch` can resolve it. Every
        // throw site AFTER the append (history assembly, the dispatch itself)
        // leaves a `sending` row that no background task will ever flip, and a
        // turn that spins on every device is exactly the bug the `sending` write
        // exists to fix — in a new costume.
        var appendedUserTurnID: UUID?
        let generation = captureGeneration

        do {
            // Resolve the conversation FIRST so we can route to
            // ITS bound REF: an existing conversation's persisted `.backend` ref
            // wins; a Watch-minted new conversation binds to the default ref. THEN
            // resolve that ref's gateway config (per-ref url/token/cert/model).
            // Decision B — an unconfigured / deleted bound ref surfaces the
            // not-configured error; NEVER silently reroute to the default.
            await ProSubscriptionStore.shared.awaitInitialAccess()
            let (conversation, stampsQuickPointer) = try await resolveActiveConversationAndBackend(
                consumeAskHint: consumeAskHint,
                mintingInto: backendRef
            )
            let conversationID = conversation.id
            let ref = conversation.backend
            let gate = CoordinatorWatchAction.directGate(for: conversation, store: store, settings: .shared)
            guard let config = WatchSettingsReader.shared.directConfig(for: conversation) else {
                if gate != nil {
                    throw WatchGatewayRefusal(message: String(
                        localized: "coordinator.voice.changed", defaultValue: "The task or settings changed. Start again.",
                        bundle: AppLocalization.bundle, locale: AppLocalization.locale
                    ))
                }
                WatchLog.error(.converse, "gateway.notConfigured", ["turn": turnTag])
                // xcstrings
                state = .error(message: String(localized: "setup.requiredOnPhone", defaultValue: "Set up your AI on iPhone first.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                return
            }
            let url = config.url
            let token = config.token
            let authScheme = config.authScheme
            let model = config.model

            // Modality stamp: typed composer turn → `watch-text`; recorded turn
            // → `watch-voice`. Mirrors iOS `iphone-text`/`iphone-voice` (the chip
            // glyph reader splits on `-`). Bound recordings are still voice, so
            // we key on `pendingTypedSend`, not on `pendingConversationID`.
            let sourceDeviceTag = pendingTypedSend ? "watch-text" : "watch-voice"
            // The same fact in the ledger's vocabulary, captured HERE beside the
            // display tag rather than at the dispatch call below: several awaits
            // sit in between, and this actor is reentrant, so a later read could
            // see a sibling turn's flag.
            let inputMode: GatewayInputMode = pendingTypedSend ? .text : .voice

            // Append the user turn to the store (source of truth before upload).
            // `status: "sending"` — matching CarPlay and iOS — is what makes a
            // wrist-dispatched turn VISIBLE as in flight on every surface: a nil
            // status reads as a resolved turn, so a wrist turn that the gateway
            // never answered looked delivered on the phone, the iPad and the Mac.
            // The uploader's completion resolves it exactly (`sent` / `failed`),
            // addressed by `userRecord.id`.
            let userRecord = try await store.appendMessage(
                role: "user",
                text: trimmed,
                conversationID: conversationID,
                sourceDevice: sourceDeviceTag,
                status: "sending"
            )
            appendedUserTurnID = userRecord.id

            // Anti-orphan: stamp the active-conversation pointer NOW —
            // right after the user-turn append, BEFORE the converse hop — for
            // EXISTING conversations too (a freshly-created one is already
            // stamped in `resolveActiveConversation`). Mirrors iOS `ConverseIntent`:
            // a process kill mid-converse must leave the user turn discoverable
            // via the pointer so the next capture continues the same thread
            // rather than orphaning it. GATED on the resolver's verdict: a
            // pinned (explicit) composer turn must not retarget the quick
            // lane — the pointer is implicit-captures-only.
            if stampsQuickPointer {
                WatchSettingsReader.shared.recordActiveConversation(conversationID)
            }

            // Build the client-owned prior-turn history (exclude the
            // just-appended user turn — the request assembler re-adds it) via
            // the shared assembler, which also resolves prior-turn image bytes
            // (the Watch was image-blind before). The parsed ref is ignored on
            // watchOS (the keep-images-inline flag is App-Group-only on iOS)
            // but passed anyway — zero call-site churn if the flag ever
            // broadcasts.
            //
            // `dispatchFileLaneID` names the lane THIS dispatch owns, and the
            // wrist must pass it like every other surface: with it nil, no prior
            // record's storedKeys are recognised as reachable, so a thread that
            // ever held a server file replays with an honesty note claiming its
            // own files "are not available in the current file-transfer lane"
            // even when nothing about the lane changed. The value is resolved
            // here rather than left to the uploader for the same reason the
            // uploader captures it: it is a dispatch-time fact.
            let assembledHistory = try await ConversationHistoryAssembler.assemble(
                conversationID: conversationID,
                excludingUserMessageID: userRecord.id,
                excludingNewUserText: trimmed,
                boundRef: RemoteAgentRef(rawString: ref),
                dispatchFileLaneID: WatchSettingsReader.shared
                    .remoteAgentFileLane(for: ref).laneID
            )
            let priorTurns = assembledHistory.turns

            guard await gate?() != false else { throw AppError.remoteAgentNotConfigured }
            guard generation == captureGeneration else { throw CancellationError() }
            // Only a live, matching turn on an active wrist may opt out of
            // the daemon-backed session. A deferred relay has no source.
            if let deliveryID = userRecord.deliveryAttemptID,
               let options = WatchSettingsReader.shared.streamingOptions(
                   for: ref, source: captureSource,
                   active: canStream(to: conversationID) && WKApplication.shared().applicationState == .active,
                   conversationID: conversationID, inFlightConversationID: inFlightConversationID
               ) {
                liveReply = WatchReplyStream(
                    conversationID: conversationID, userMessageID: userRecord.id,
                    deliveryAttemptID: deliveryID, options: options, fingerprint: config.cert
                )
                ForegroundReplyRecovery.shared.begin(messageID: userRecord.id, deliveryAttemptID: deliveryID)
            }
            // Persist in-flight markers for wrist-drop restoration.
            let startedAt = Date()
            persistInFlight(conversationID: conversationID, startedAt: startedAt)
            WatchLog.note(.converse, "converse.send", ["turn": turnTag, "priorTurns": priorTurns.count])
            state = .waiting(startedAt: startedAt)

            // Start the converse upload. The stamping verdict rides
            // along so the reply-time pointer refresh obeys the same
            // implicit-only rule as the pre-hop stamp above.
            try await WatchAudioUploader.shared.uploadConverse(
                ref: ref,
                url: url,
                token: token,
                authScheme: authScheme,
                model: model,
                priorTurns: priorTurns,
                priorTurnShape: assembledHistory.shape,
                newUserText: trimmed,
                conversationID: conversationID,
                // Exact per-message status flips (sent / failed / cancelled).
                // The conversation-wide fallback ALIASES sibling in-flight turns,
                // and "the wrist serializes its own turns" proves only that the
                // Watch does not race itself — an iPhone, Mac, CarPlay or share
                // turn can be writing this same conversation right now.
                userMessageID: userRecord.id,
                // How the user PRODUCED this turn. Passed explicitly rather than
                // re-derived from the source-device tag inside the uploader: the
                // tag is a display fact, and the uploader is one layer too far
                // from the composer to know that a bound recording is still voice.
                inputMode: inputMode,
                stampsActiveConversation: stampsQuickPointer,
                stream: liveReply, coordinatorGate: gate
            )
        } catch {
            // Log the cause BEFORE `clearInFlight()` wipes the turn tag.
            WatchLog.error(.converse, "converse.start.failed", ["turn": turnTag, "code": (error as? AppError)?.errorCode ?? -1])
            // Resolve the durable user turn, if one was written. The throw
            // happened after the append and at or before dispatch, so no
            // background task exists to flip it and `failed` is the honest
            // terminal — the same classification the user is about to read in
            // the error state, so the phone explains the turn the same way.
            // EXACT id only: this device knows precisely which turn it wrote.
            if let appendedUserTurnID {
                await store.failTurn(
                    messageID: appendedUserTurnID,
                    classification: ConversationStore.TurnFailureClassification(
                        failureCode: (error as? AppError)?.errorCode
                    )
                )
            }
            guard generation == captureGeneration else { return }
            liveReply?.endRecovery()
            clearInFlight()
            let message = (error as? AppError)?.errorDescription
                ?? (error as? WatchGatewayRefusal)?.message
                ?? (error as? WorkProjectAccessError)?.errorDescription
                ?? String(localized: "error.unreachable.retry", defaultValue: "Couldn't reach your AI. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            state = .error(message: message)
        }
    }

    /// Deferred-relay drain entry (`AppleRelayPendingQueue.drain`): run the
    /// converse hop for a transcript whose audio was captured EARLIER (iPhone
    /// unreachable at record time). Without this dispatch the drained ask never
    /// reached the agent — the transcript notification implied success for a
    /// turn that silently died in the queue. Re-pins the original thread when
    /// the capture was bound (in-thread composer voice) so the deferred ask
    /// lands in the SAME conversation; nil with a named `addressedTo` mints
    /// against THAT gateway (the Ask chooser's pick, replayed from the entry);
    /// nil with neither (headless capture, or a pre-binding queue blob) falls
    /// through the resolver's pointer/new-default path WITH
    /// the in-app Ask hint excluded (`consumeAskHint: false`) — the one-shot
    /// hint belongs to a LIVE Ask, never to a turn captured earlier. Always
    /// voice modality. CALLER CONTRACT: dispatch only when
    /// `canAcceptDeferredDispatch` (the drain/reconcile gate) — this writes
    /// the shared pin + drives the live state machine, and it OCCUPIES the
    /// machine synchronously on entry (see below).
    /// `addressedTo` is the gateway the ORIGINAL capture named, read off the
    /// queue entry: an Ask chooser row starts a `.new` draft, so there is no
    /// conversation to pin and the pick would otherwise be unrecoverable by the
    /// time this runs. It mints against that gateway instead of falling through
    /// to the pointer / default arms — the difference between a deferred ask
    /// reaching the gateway it was spoken to and reaching whichever one happens
    /// to be default when the phone comes back.
    func startDeferredConverseHop(
        transcript: String,
        boundTo conversationID: UUID?,
        addressedTo backendRef: String? = nil
    ) async {
        // Occupy the state machine SYNCHRONOUSLY, before the first await:
        // `startConverseHop` only reaches its own `state = .waiting`
        // assignment after several awaits (conversation fetch, user-turn
        // append, history assembly — slow on long threads). If the machine
        // stayed `.idle` across that window, a concurrently scheduled drain
        // Task / late-reply reconcile / user capture would pass the
        // `canAcceptDeferredDispatch` (or `state == .idle`) gate and dispatch
        // a SECOND concurrent hop — state clobber + `persistInFlight`
        // clobber. Entering `.waiting` early is safe: every terminal inside
        // `startConverseHop` assigns state explicitly (the empty-transcript
        // guard resets to `.idle`, errors set `.error`, the happy path
        // re-assigns `.waiting` with its own `startedAt`), so the machine
        // can never wedge in this provisional state.
        state = .waiting(startedAt: Date())
        // No auto-speak source for a deferred drain: the Apple-relay deferred
        // reply is temporally detached from the wrist-raise that captured it —
        // speaking it unprompted minutes later would be a jump-scare, so
        // deferred replies must stay silent (nil source fails the verdict).
        captureSource = nil
        // OWN THIS HOP, AND NOTHING ELSE'S. Two separate things are settled in
        // one write, and both are load-bearing:
        //
        //   • The live draft's request, if one was still latched, is DROPPED.
        //     `recordMint` stamps its outcome with whatever request holds the
        //     machine, and a deferred drain replays a capture from MINUTES ago
        //     — that draft would otherwise adopt an older turn's conversation.
        //     The four terminal boundaries normally clear this, but the
        //     claim-nil resets do not go through them, so the invariant is
        //     asserted HERE rather than assumed of every caller.
        //   • A token of this hop's own is latched in its place, because the
        //     machine is OCCUPIED from here until the mint several awaits
        //     later, and an unowned `.waiting` is exactly the shape
        //     `liveTurnOwns` reads as a restored wait — an older Chat reply
        //     landing in that window took the machine back to `.idle`, a Work
        //     capture started on it, and this hop's resumed `.waiting` then
        //     wrote over a live recording whose Stop no longer saved anything.
        //     The token is never a route nonce, so no draft can adopt the mint
        //     it stamps (`recordMint` compares the two ids).
        let hopRequestID = UUID()
        deferredHopRequestID = hopRequestID
        captureRequestID = hopRequestID
        pendingConversationID = conversationID
        // Deferred drains are EXPLICIT for pointer purposes (they replay an
        // old turn; they must not retarget where the next headless capture
        // lands) — matches the pre-merge behavior of the bound path.
        pendingPinStampsQuickPointer = false
        pendingTypedSend = false
        // The lane, stamped rather than inherited. A Work capture that failed
        // and was dismissed leaves `.work` on the machine, and a deferred CHAT
        // turn taking that machine over would run a real gateway hop under the
        // launchpad's "Saving to Work…" caption — the one sentence a gateway
        // turn must never be described by.
        captureDestination = .chat
        workCaptureOutcome = nil
        await startConverseHop(
            transcript: transcript,
            consumeAskHint: false,
            mintingInto: conversationID == nil ? backendRef : nil
        )
    }

    /// Keep the resolved row so a Coordinator task's seal and identity
    /// come from the same read. Existing chats route to their persisted `.backend`
    /// ref STRING verbatim ("openclaw" / "hermes" / "custom_<uuid>"); a
    /// Watch-MINTED new conversation binds to the ref the capture NAMED — the
    /// live Ask hint, or `mintingInto` for the deferred replay of one — and to
    /// `WatchSettingsReader.shared.defaultBackendRef` only when it named none.
    ///
    /// CORRECTNESS FIX (Decision B — no silent reroute): an existing
    /// conversation's persisted ref is passed through UNCHANGED — it is NOT
    /// coerced to the default. An unknown / deleted bound ref then resolves nil
    /// in the downstream `remoteAgentConfig(for:)` gate and surfaces the
    /// not-configured error, rather than silently rerouting the turn to a
    /// different gateway. (The old enum-coercion path forced `?? defaultBackend`,
    /// which violated the invariant; this returns the raw ref so the gate honors it.)
    ///
    /// `stampsQuickPointer` is the stamping verdict for the per-device
    /// active-conversation pointer: only IMPLICIT (headless / Ask / minted)
    /// turns may write the quick lane; the pinned in-thread composer is
    /// EXPLICIT and returns `false`, gating both the anti-orphan pre-hop
    /// stamp in `startConverseHop` and the uploader's reply-time stamp.
    private func resolveActiveConversationAndBackend(
        consumeAskHint: Bool,
        mintingInto addressedRef: String? = nil
    ) async throws -> (conversation: ConversationRecord, stampsQuickPointer: Bool) {
        // Composer-bound path: the in-thread composer pinned a specific
        // conversation. Look it up + route to its persisted ref VERBATIM.
        // CRITICAL: do NOT consume the in-app-Ask hint here — the always-new
        // flow's hint must survive a parallel bound send untouched.
        if let boundID = pendingConversationID {
            // NO GATEWAY GATE HERE, deliberately: an EXISTING conversation is
            // locked to the gateway it was created with. One whose bound
            // gateway is missing keeps its current refusal, its current copy
            // and its binding — the wrist never reroutes, rescues or
            // substitutes a configured ref for it.
            if let record = try await store.fetchConversation(id: boundID) {
                // Verdict rides the pin: an EXPLICIT composer / deferred-drain
                // pin must NOT touch the quick lane (the pointer is
                // implicit-captures-only, so composing in an old thread can't
                // hijack where the next headless capture lands), while an
                // IMPLICIT pin (`startCapture(boundTo: .existing)` — the
                // headless trigger continuing the quick lane) keeps stamping
                // so the pointer TTL extends. Each pin site sets the flag.
                return (record, pendingPinStampsQuickPointer)
            }
            // Bound conversation vanished (deleted on another device between
            // the composer mount and the send). Surface as not-found rather
            // than silently rerouting into a new thread.
            throw ConversationStore.StoreError.conversationNotFound
        }

        // In-app "Ask" path: a one-shot hint forces ALWAYS-NEW + an explicit
        // gateway binding (chosen / only / default), as a ref STRING. Consume it
        // FIRST so it short-circuits the headless session-continuation policy
        // below. Headless triggers never set the hint, so their behavior is
        // byte-for-byte unchanged (they fall through to the policy/pointer logic).
        // Deferred-drain turns skip this branch entirely (`consumeAskHint ==
        // false`): the hint belongs to a LIVE Ask, never to an earlier capture.
        if consumeAskHint, let ref = WatchSettingsReader.shared.consumePendingInAppNewConversationBackend() {
            let record = try await store.createConversation(backend: ref)
            WatchSettingsReader.shared.recordActiveConversation(record.id)
            // LAZY-MINT ADOPTION: a `.new` draft shell pushed onto the nav stack
            // started with a nil conversationID — publish the real id NOW so the
            // open thread binds its overlay / busy banner / reply refresh to it.
            recordMint(record.id)
            return (record, true)
        }
        // Deferred turn that NAMED its gateway. The live Ask arm above is the
        // same decision one hop earlier — always-new, bound to the ref the row
        // carried — and this is that decision replayed from the queue for a
        // capture whose hint was never consumable here. It precedes the pointer
        // branch for exactly the reason the hint branch does: a pick is not a
        // continuation, and an explicit destination must never be resolved into
        // whichever thread the pointer happens to hold. An unconfigured ref is
        // left to `remoteAgentConfig(for:)` below, as the live arm leaves it —
        // refusing a NAMED gateway here would substitute the very default this
        // branch exists to avoid.
        if let addressedRef {
            let record = try await store.createConversation(backend: addressedRef)
            WatchSettingsReader.shared.recordActiveConversation(record.id)
            recordMint(record.id)
            return (record, true)
        }
        // The pointer arm CONTINUES the thread the person is currently in, and
        // it decides that at hop time. A live capture may do that; a REPLAY may
        // not — `consumeAskHint == false` marks one, and
        // `startDeferredConverseHop` is its only caller. An entry that arrives
        // here with neither a pin nor an addressed ref was an ALWAYS-NEW
        // capture by construction: every capture that continues a thread pins
        // it (`.existing`), and both of the always-new paths (the Ask chooser
        // and the headless trigger) name a gateway — one on the entry, and on
        // builds that predate that field only in the one-shot hint, which the
        // replay is forbidden to read. So the honest replay is the mint below;
        // appending an old always-new capture to whichever thread the pointer
        // happens to hold minutes later puts the person's words in a
        // conversation they never spoke them into.
        if consumeAskHint, let pointerID = WatchSettingsReader.shared.resolveActiveConversationID() {
            // Confirm it still exists locally (could have been deleted on
            // another device) AND read its bound ref VERBATIM. Targeted fetch
            // by id — never load the whole roster to find one (mirrors the
            // sibling `resolveHeadlessCaptureTarget`).
            if let record = try await store.fetchConversation(id: pointerID) {
                // Default-gateway re-check: a TTL-fresh pointer continues only
                // a thread bound to the CURRENT default gateway — the default
                // may have been re-pointed since the stamp, and an implicit
                // capture must follow the default, never a stale binding. A
                // mismatch falls through to mint a fresh default-bound
                // conversation below.
                if record.backend == WatchSettingsReader.shared.defaultBackendRef {
                    return (record, true)
                }
            }
        }
        // Mint a new conversation bound to the default ref — but only if the
        // wrist can actually send there. This arm is reached by the
        // deferred-relay drain and by a relaunched background-STT process whose
        // one-shot Ask hint is already gone: paths where the audio exists but
        // the pre-record gate never ran. Refusing BEFORE `createConversation`
        // is what keeps a broken default from leaving an orphan thread behind.
        //
        // Gated ONLY when something is configured. An EMPTY configured set is
        // the ambiguous reading (I3 — a Keychain blackout looks exactly like a
        // fresh install), so it falls through, mints, and lets the existing
        // `remoteAgentConfig(for:)` gate below show the existing "set up on
        // iPhone" sentence.
        let defaultRef = WatchSettingsReader.shared.defaultBackendRef
        let configured = WatchSettingsReader.shared.configuredBackendRefs()
        if !configured.isEmpty, let refusal = headlessGatewayRefusal(configured: configured) {
            throw WatchGatewayRefusal(message: refusal)
        }
        let record = try await store.createConversation(backend: defaultRef)
        WatchSettingsReader.shared.recordActiveConversation(record.id)
        recordMint(record.id)
        return (record, true)
    }

    /// Called by the background converse delegate when the reply lands and the
    /// app is still (or again) frontmost. The reply is ALREADY appended to the
    /// store by the converse delegate, so the open thread surfaces it as a
    /// bubble via `.conversationsDidChange` → `refreshThread` with
    /// scroll-to-bottom — there is no transient reply card any more. This method
    /// just clears the in-flight markers + resets the live machine to idle (so a
    /// pinned-thread overlay / busy banner drops). Guards on conversation match
    /// so a stale reply for a different thread doesn't reset a newer turn.
    func handleBackgroundReply(_ reply: String, conversationID: UUID, messageID: UUID) {
        // A previous request in the same conversation cannot settle or
        // speak over this one. An early voice owns the entire reply,
        // including an interrupted attempt that is now silent.
        if let liveReply {
            guard messageID == liveReply.messageID else { return }
            liveReply.landed(reply)
        }
        // AUTO-SPEAK VERDICT — computed FIRST, before ANY branch below reaches
        // `clearInFlight` (which wipes both `captureSource` and the in-flight
        // pin the verdict matches against). Pure decision (unit-tested in
        // `WatchAutoSpeakVerdictTests`); a true verdict only ARMS the one-shot
        // coordinator — the thread view performs the actual speak through its
        // own `ThreadSpeaker`, so the bubble shows the playing state + pause
        // control and audio ownership stays single.
        // Stage the one-shot speak whenever the reply is ELIGIBLE (a voice turn,
        // toggle on, matching the in-flight conversation) — regardless of whether
        // the app is `.active` RIGHT NOW. The "safe to play now" gate lives at the
        // play site (`attemptAutoSpeak`), which re-fires on the wrist-raise, so a
        // reply that lands wrist-down still speaks when the user raises their
        // wrist to look (within the mailbox freshness window). A wrist-down reply
        // ALSO posts a notification whose tap speaks — same mailbox.
        let speaks = WatchAutoSpeakVerdict.shouldAutoSpeak(
            source: captureSource,
            replyConversationID: conversationID,
            inFlightConversationID: inFlightConversationID,
            toggleOn: WatchSettingsReader.shared.readRepliesAloud()
        )
        if speaks && liveReply?.claimedSpeech != true && liveReply?.detached != true {
            // Carry the EXACT reply (id + text) the converse delegate just
            // appended — the open thread speaks THIS reply, not the latest
            // agent bubble re-derived from a not-yet-refreshed array.
            AutoSpeakMailbox.shared.request(conversationID, messageID: messageID, text: reply)
        }
        // Only act on the live machine if we're waiting on THIS conversation
        // (or idle after a wrist-drop where the view was torn down).
        if case .waiting = state {
            // proceed
        } else if case .uploading = state {
            // background-STT chained → converse; also accept
        } else {
            // Not actively showing this turn — the store + thread refresh carry it.
            forgetPersistedInFlight(forConversation: conversationID)
            // The machine may already be idle here (wrist-drop teardown) —
            // give queued deferred relays the same chance to dispatch as the
            // main path below. `drain()` self-gates, so a busy state no-ops.
            Task { @MainActor in
                await AppleRelayPendingQueue.shared.drain()
            }
            return
        }
        // Match the TAKEOVER to the turn, not just the marker clear (the
        // failure counterpart does the same). Two ways a reply can be somebody
        // else's:
        //
        //   • The machine is running a WORK capture. No gateway reply can be
        //     its completion — Work reaches no gateway at all — so this is an
        //     older Chat turn's reply arriving while a private save is in
        //     flight. Releasing the machine here would hand it to the next
        //     capture mid-save, and the Work relay's own `recordingFileURL =
        //     nil` would then take that replacement capture's handle with it
        //     ("Recording file not found" on a Stop the person just pressed).
        //   • The reply is not the live turn's (`liveTurnOwns`). An older
        //     turn's reply must not reset a newer turn's wait — or, with no pin
        //     minted yet, release a capture that is still uploading; the store
        //     and the thread refresh carry it, exactly as they do when the
        //     machine is not showing a turn at all.
        //
        // Either way the OLD turn's persisted marker still goes (it is dead
        // either way) and the queue still gets its dispatch chance — but the
        // live capture's pins, hint and request id stay exactly where they are.
        if captureDestination == .work || !liveTurnOwns(conversationID) {
            forgetPersistedInFlight(forConversation: conversationID)
            Task { @MainActor in
                await AppleRelayPendingQueue.shared.drain()
            }
            return
        }
        clearInFlight(forConversation: conversationID)
        state = .idle
        recordingTime = 0
        // Idle edge after an agent reply — the canonical moment to dispatch a
        // deferred relay entry (the live turn that blocked it just finished).
        Task { @MainActor in
            await AppleRelayPendingQueue.shared.drain()
        }
    }

    /// Failure counterpart of `handleBackgroundReply` — called by the
    /// background delegates (via `WatchAudioUploader.surfaceTurnFailure`) when
    /// a turn FAILS (transport / HTTP / decode). Load-bearing while the app is
    /// live: foreground notification banners are suppressed
    /// (`WatchNotificationDelegate.willPresent`), so without this transition
    /// the `.waiting`/`.uploading` spinner persists with ZERO feedback until
    /// pop-to-root or relaunch (the 600 s stale-guard only runs on
    /// restore-from-idle). Same guards as the success path, for the same
    /// reasons: only transition when the live machine is actually showing a
    /// turn, when the lane it is showing is CHAT, and when the failure is that
    /// turn's own. A resurrected OLD task's failure (conversation B) must not
    /// overwrite the machine while it waits on a NEWER turn (conversation A),
    /// or B's error masquerades as A's and A's later success can't restore the
    /// machine. `conversationID` nil = an unmatchable turn (STT task / failed
    /// metadata decode) — those can't be pin-checked, so they keep the takeover
    /// (and clear the in-flight marker unconditionally).
    func handleBackgroundFailure(_ message: String, conversationID: UUID?) {
        if case .waiting = state {
            // proceed
        } else if case .uploading = state {
            // STT stage, or background-STT chained → converse; also accept
        } else {
            // Not actively showing this turn — the notification carries it.
            if let conversationID { forgetPersistedInFlight(forConversation: conversationID) }
            return
        }
        // Match the TAKEOVER to the LANE and the turn, exactly as
        // `handleBackgroundReply` does — same two ways it can be somebody
        // else's, and the same reason each one matters:
        //
        //   • The machine is running a WORK capture. No gateway failure can be
        //     its completion (Work forces the iPhone relay, so it reaches
        //     neither the background-STT funnel nor the `.uploading` watchdog
        //     — both of which pass `conversationID: nil` and are CHAT-only).
        //     Releasing a live save to `.error` would admit the next capture
        //     while Work's pipeline is still running, and that pipeline's
        //     `recordingFileURL = nil` would erase the replacement's handle.
        //   • The failure is not the live turn's. A nil `conversationID` is an
        //     unmatchable turn (STT task / failed metadata decode) and keeps
        //     the takeover, because it is the only thing that unsticks a live
        //     `.uploading` chat machine.
        if captureDestination == .work {
            if let conversationID { forgetPersistedInFlight(forConversation: conversationID) }
            return
        }
        if let conversationID, !liveTurnOwns(conversationID) {
            // A different turn's failure — keep the live wait (or the live
            // capture) exactly as it is; the notification carries it. Only the
            // dead turn's persisted marker goes.
            forgetPersistedInFlight(forConversation: conversationID)
            return
        }
        if let conversationID {
            clearInFlight(forConversation: conversationID)
        } else {
            clearInFlight()
        }
        state = .error(message: message)
    }

    /// Restore the in-flight or completed state when the view reappears mid-wait
    /// (wrist re-raised). If the reply already landed in the store, show it;
    /// otherwise restore the thinking view from the persisted `startedAt`.
    func restoreInFlightStateIfNeeded() {
        // Only restore from idle — don't stomp an active recording / live wait.
        guard state == .idle else { return }
        guard let (conversationID, startedAt) = loadInFlight() else { return }

        // Re-attach the turn correlation id from the App-Group mirror so a
        // restored wait keeps the same greppable id as its capture/STT logs.
        if inFlightTurnID == nil, let raw = appGroupDefaults.string(forKey: Self.inFlightTurnKey) {
            inFlightTurnID = UUID(uuidString: raw)
        }

        let generation = captureGeneration

        Task {
            // If the agent reply already landed (last message is an agent turn
            // newer than startedAt), the thread already shows it as a bubble —
            // just clear in-flight + stay idle. Otherwise restore the thinking
            // state so the busy banner reappears above the composer.
            let records = try? await store.fetchMessages(for: conversationID)

            // RE-CHECK AFTER THE AWAIT. The `state == .idle` guard above was
            // read before this fetch, and the fetch is the whole window in
            // which the user can start a capture — this method runs from
            // `WatchNoteView.onAppear`, i.e. the exact moment they come back to
            // the app and press Ask. `startCapture` enters `.arming`
            // synchronously, so a stomp here is not theoretical: writing
            // `.idle` (or an OLD turn's `.waiting`) over it would strand the
            // new draft on a spinner with no recording behind it, and
            // `clearInFlight()` would take the new turn's pins down with it.
            // `startDeferredConverseHop` documents this same hazard and answers
            // it by occupying the machine synchronously; restore cannot do that
            // (it does not yet know whether there is anything to restore), so it
            // yields to whoever took the machine instead.
            guard state == .idle, generation == captureGeneration else {
                WatchLog.note(.capture, "restore.superseded", ["state": state.phaseKind])
                return
            }

            if let last = records?.last,
               last.role == "agent",
               last.createdAt >= startedAt {
                clearInFlight()
                state = .idle
                recordingTime = 0
            } else {
                // Reply not in yet — restore the thinking state. Stamp the lane
                // with it: only a GATEWAY turn ever reaches `.waiting` (Work
                // goes straight back to `.idle`), and a `.work` stamp left over
                // from a dismissed Work error would both caption this wait
                // "Saving to Work…" and make its reply look like it belongs to
                // somebody else.
                captureDestination = .chat
                state = .waiting(startedAt: startedAt)
            }
        }
    }

    // MARK: - In-flight persistence (wrist-drop restoration)

    private static let inFlightConversationKey = "watch.inFlight.conversationID"
    private static let inFlightStartedAtKey = "watch.inFlight.startedAt"
    private static let inFlightTurnKey = "watch.inFlight.turnID"
    private static let foregroundWaitKey = "watch.inFlight.foreground"

    /// A process restart cannot resume the ephemeral transfer. Remove
    /// only its own wait marker before the thread tries to restore it.
    /// The shared recovery writer checks exact delivery IDs in the store.
    func recoverForegroundReplyAtLaunch() {
        if appGroupDefaults.bool(forKey: Self.foregroundWaitKey), liveReply == nil {
            if let marker = persistedInFlightMarker() {
                forgetPersistedInFlight(forConversation: marker.conversationID)
            }
        }
        ForegroundReplyRecovery.shared.recoverAtLaunch()
    }

    private var appGroupDefaults: any DefaultsStore {
        SettingsDependencies.processDefault.defaults
    }

    private func persistInFlight(conversationID: UUID, startedAt: Date) {
        appGroupDefaults.set(liveReply != nil, forKey: Self.foregroundWaitKey)
        appGroupDefaults.set(conversationID.uuidString, forKey: Self.inFlightConversationKey)
        appGroupDefaults.set(startedAt.timeIntervalSinceReferenceDate, forKey: Self.inFlightStartedAtKey)
        // Mirror the turn correlation id so a wrist-drop restoration re-attaches
        // the SAME id its capture/STT logs used (in-memory id is lost on relaunch).
        // Clear it when this turn has none (e.g. a deferred-relay drain), so a
        // PRIOR turn's persisted id can never be restored against this one.
        if let turn = inFlightTurnID {
            appGroupDefaults.set(turn.uuidString, forKey: Self.inFlightTurnKey)
        } else {
            appGroupDefaults.removeObject(forKey: Self.inFlightTurnKey)
        }
    }

    /// The persisted marker exactly as written — no TTL rule, no side effects.
    /// Split out because the two readers apply the TTL differently:
    /// `loadInFlight()` CLEARS a dead marker (it is restoring the state machine
    /// and must not restore a stuck thinking view), while
    /// `liveTurnStartedAt(for:now:)` must not write at all (it renders a list
    /// row).
    private func persistedInFlightMarker() -> (conversationID: UUID, startedAt: Date)? {
        guard let raw = appGroupDefaults.string(forKey: Self.inFlightConversationKey),
              let id = UUID(uuidString: raw) else { return nil }
        let stamp = appGroupDefaults.double(forKey: Self.inFlightStartedAtKey)
        guard stamp > 0 else { return nil }
        return (id, Date(timeIntervalSinceReferenceDate: stamp))
    }

    private func loadInFlight() -> (UUID, Date)? {
        guard let marker = persistedInFlightMarker() else { return nil }
        // Stale guard: an in-flight marker older than the resource timeout is
        // dead (the turn was dropped). Clear + ignore so we never restore a
        // permanently-stuck thinking view.
        guard Date().timeIntervalSince(marker.startedAt) < Constants.remoteAgentConverseResourceTimeout else {
            clearInFlight()
            return nil
        }
        return (marker.conversationID, marker.startedAt)
    }

    /// When THIS WRIST started a turn for `conversationID`, or nil when this
    /// device holds no live turn for it. The wrist's answer to
    /// `ConversationActivityResolver`'s `locallyLiveSince:` — the thing a stored
    /// `status == "sending"` cannot tell you, because that row may have been
    /// written by the iPhone and mirrored here via CloudKit.
    ///
    /// Exposed here rather than read from the defaults keys at the call site:
    /// the key literals are `private static` on this type and a duplicated Watch
    /// constant is a known runtime footgun (rename one copy, silently lose the
    /// other). Same TTL rule as `loadInFlight()`, but it NEVER clears — a list
    /// row rendering must not write, and a resolver input is never a reason to
    /// write anything.
    ///
    /// Reads the observable `state` deliberately, and NOT as a gate: a headless
    /// background relaunch has a live marker with an `.idle` machine, so gating
    /// would under-report. The read exists so a SwiftUI `body` calling this
    /// registers an Observation dependency on the state machine, which flips on
    /// the SAME transitions that write and clear the marker (`persistInFlight`
    /// → `.waiting`; `clearInFlight` → `.idle` / `.error`). Without it the
    /// App-Group marker publishes nothing and an on-screen row would keep its
    /// stale status word until the next store notification.
    func liveTurnStartedAt(for conversationID: UUID, now: Date = Date()) -> Date? {
        _ = state
        guard let marker = persistedInFlightMarker(),
              marker.conversationID == conversationID,
              now.timeIntervalSince(marker.startedAt) < Constants.remoteAgentConverseResourceTimeout else {
            return nil
        }
        return marker.startedAt
    }

    private func clearInFlight() {
        liveReply = nil
        appGroupDefaults.removeObject(forKey: Self.inFlightConversationKey)
        appGroupDefaults.removeObject(forKey: Self.inFlightStartedAtKey)
        appGroupDefaults.removeObject(forKey: Self.foregroundWaitKey)
        appGroupDefaults.removeObject(forKey: Self.inFlightTurnKey)
        inFlightTurnID = nil
        // Reset-to-idle: also drop any unconsumed in-app Ask hint so a failed
        // converse hop can't leave it for a later headless trigger.
        WatchSettingsReader.shared.clearPendingInAppNewConversationBackend()
        // Drop the composer-bound pin on the same reset boundary — symmetric
        // with the headless-hint clear, so a failed bound send can't re-route a
        // later capture.
        pendingConversationID = nil
        mintedConversationID = nil
        captureRequestID = nil
        pendingTypedSend = false
        captureSource = nil
    }

    /// Clear only when the persisted marker matches `conversationID` — avoids a
    /// late reply for an old turn wiping a freshly-started one.
    ///
    /// Reserved for a completion the LIVE machine owns (`liveTurnOwns`). Every
    /// other caller wants `forgetPersistedInFlight(forConversation:)`: a marker
    /// match is not ownership, and the full reset takes the pins, the one-shot
    /// Ask hint and the request id with it.
    private func clearInFlight(forConversation conversationID: UUID) {
        if let raw = appGroupDefaults.string(forKey: Self.inFlightConversationKey),
           raw == conversationID.uuidString {
            clearInFlight()
        }
    }

    /// Drop the persisted marker for a turn that is NOT the live machine's —
    /// and NOTHING else.
    ///
    /// The dead turn's marker must go either way (it is what a later restore
    /// would resurrect a thinking view from), but the pins, the one-shot Ask
    /// hint and the request id belong to whatever is running NOW. Reaching for
    /// the full `clearInFlight()` here is how an older gateway turn's reply
    /// stripped a newer Ask of the gateway it was addressed to — the ref lived
    /// only in the hint until the hop consumed it — and handed a live Work save
    /// to the next capture.
    private func forgetPersistedInFlight(forConversation conversationID: UUID) {
        guard let raw = appGroupDefaults.string(forKey: Self.inFlightConversationKey),
              raw == conversationID.uuidString else { return }
        appGroupDefaults.removeObject(forKey: Self.inFlightConversationKey)
        appGroupDefaults.removeObject(forKey: Self.inFlightStartedAtKey)
        appGroupDefaults.removeObject(forKey: Self.foregroundWaitKey)
        appGroupDefaults.removeObject(forKey: Self.inFlightTurnKey)
    }

    /// Whether a background completion for `conversationID` belongs to the turn
    /// the live machine is showing.
    ///
    /// A pin (composer pin or minted draft) answers it exactly. With NO pin
    /// there are two very different machines, and `captureRequestID` is what
    /// tells them apart:
    ///
    ///   • Nobody holds it → a restored wait (the wrist dropped, or the process
    ///     relaunched and `restoreInFlightStateIfNeeded` put the thinking view
    ///     back from the persisted marker alone). Its reply is exactly this
    ///     one; the takeover is the whole point.
    ///   • A request holds it → something is LIVE on the machine and has minted
    ///     nothing yet, so it has no reply and no failure of its own. The
    ///     completion is an older turn's, and treating it as this one's
    ///     releases a machine mid-upload. Both kinds of holder count: a capture
    ///     (`startCapture` / `startWorkCapture`) and a deferred dispatch, which
    ///     latches `deferredHopRequestID` before its first suspension precisely
    ///     so this answers false across its unminted window.
    private func liveTurnOwns(_ conversationID: UUID) -> Bool {
        if let live = inFlightConversationID { return live == conversationID }
        return captureRequestID == nil
    }

    /// Retry from error state
    func retry() {
        guard case .error = state else { return }
        if recordingFileURL != nil {
            // Retry the same captured audio — the converse hop will re-consume
            // any pending in-app Ask hint, so the retry binds to the chosen
            // gateway. Leave the hint in place.
            processRecording()
        } else {
            // No audio to retry (converse-stage failure / relay hand-off) —
            // this is a dismiss, not a retry; the error views label it so
            // (`canRetry`).
            dismissError()
        }
    }

    /// Reset from `.error(...)` back to `.idle` WITHOUT retrying — mirrors iOS
    /// `InAppAudioRecorder.dismissError()`. Drops any preserved capture, the
    /// unconsumed in-app Ask hint AND the bound-thread pin (an abandoned turn
    /// must never re-route a later capture), so a fresh send/record starts clean.
    func dismissError() {
        guard case .error = state else { return }
        cleanupRecordingFile()
        compressedAudioData = nil
        compressedAudioFormat = nil
        WatchSettingsReader.shared.clearPendingInAppNewConversationBackend()
        pendingConversationID = nil
        mintedConversationID = nil
        captureRequestID = nil
        pendingTypedSend = false
        captureSource = nil
        state = .idle
        recordingTime = 0
        // Idle edge — entries that queued up while the error toast blocked
        // the machine (the old drain gated on `.idle` and deadlocked behind
        // the relay-timeout toast until this very tap — defect 4) get their
        // dispatch chance now. `drain()` self-gates + guards re-entry.
        Task { @MainActor in
            await AppleRelayPendingQueue.shared.drain()
        }
    }

    /// Reset the relay-deferral toast (`.error` + `lastErrorIsRelayDeferral`)
    /// back to `.idle`. Called by `AppleRelayPendingQueue` when a deferred
    /// reply lands — the toast's promise ("your transcript will arrive when
    /// it reconnects") was just kept, so it must not linger. Provenance-
    /// gated: any OTHER `.error` is left untouched, so a background reply can
    /// never stomp an unrelated error the user is reading. Reuses
    /// `dismissError()` wholesale — same reset semantics, including the
    /// hint/pin clears (the deferred hop about to be dispatched re-pins via
    /// `startDeferredConverseHop(boundTo:)` anyway).
    func clearRelayDeferralError() {
        guard case .error = state, lastErrorIsRelayDeferral else { return }
        dismissError()
    }

    // MARK: - Timer

    private func startTimer() {
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .recording else { return }
                self.recordingTime += 0.1
            }
        }
        RunLoop.current.add(recordingTimer!, forMode: .common)
    }

    private func stopTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
    }

    /// Schedule the soft-warning and hard-auto-stop timers for the current
    /// recording. Soft warning fires `warningOffset` seconds before the cap;
    /// hard stop calls `stopRecording()` at the cap (which advances the state
    /// machine and uploads — without this, the recorder silently goes idle
    /// at the cap and the UI keeps incrementing the elapsed time).
    private func scheduleDurationGuards() {
        let warningInterval = Constants.maxAudioDuration - Constants.maxAudioDurationWarningOffset
        if warningInterval > 0 {
            let warning = Timer.scheduledTimer(withTimeInterval: warningInterval, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.state == .recording else { return }
                    self.nearMaxDuration = true
                    WKInterfaceDevice.current().play(.notification)
                }
            }
            RunLoop.current.add(warning, forMode: .common)
            warningTimer = warning
        }

        let stop = Timer.scheduledTimer(withTimeInterval: Constants.maxAudioDuration, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .recording else { return }
                self.stopRecording()
            }
        }
        RunLoop.current.add(stop, forMode: .common)
        maxDurationStopTimer = stop
    }

    private func cancelDurationGuards() {
        warningTimer?.invalidate()
        warningTimer = nil
        maxDurationStopTimer?.invalidate()
        maxDurationStopTimer = nil
    }

    // MARK: - Audio Session Interruption

    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in
                self?.handleInterruption(notification)
            }
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard state == .recording,
              let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        if type == .ended {
            // Resume rides the coordinator's FIFO config lane exactly like
            // the arm: the reactivation IPC can stall like the initial
            // activate (never block MainActor), and it must never land on a
            // session a newer turn owns — `runConfig` re-checks the claim at
            // issue time and skips a superseded tenure's op. setActive(true)
            // ONLY: the category is still `.record` from the arm, so
            // re-issuing setCategory here would just be a second stomp
            // vector for zero gain. Generation snapshot across the hop: a
            // stop/cancel landing mid-IPC must not resurrect a dead recorder
            // into a machine that already moved on.
            guard let claim = sessionClaim else {
                WatchLog.note(.capture, "capture.interrupt.stale", ["turn": turnTag])
                return
            }
            let generation = captureGeneration
            Task {
                do {
                    let configured = try await sessionCoordinator.runConfig(for: claim) {
                        try AVAudioSession.sharedInstance().setActive(true)
                    }
                    // Skipped op (superseded claim) or a machine that moved
                    // on mid-IPC — either way the turn is dead.
                    guard configured, state == .recording, generation == captureGeneration else {
                        WatchLog.note(.capture, "capture.interrupt.stale", ["turn": turnTag])
                        return
                    }
                    let resumed = audioRecorder?.record() ?? false
                    WatchLog.note(.capture, "capture.interrupt.resumed", ["turn": turnTag, "ok": resumed])
                } catch {
                    WatchLog.error(.capture, "capture.interrupt.reactivateFailed", ["turn": turnTag, "code": (error as NSError).code])
                }
            }
        }
    }

    private func removeInterruptionObserver() {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
    }

    // MARK: - Cleanup

    private func cleanupRecordingFile() {
        if let url = recordingFileURL {
            try? FileManager.default.removeItem(at: url)
            recordingFileURL = nil
        }
    }
}
