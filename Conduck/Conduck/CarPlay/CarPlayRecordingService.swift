// SPDX-License-Identifier: Apache-2.0

// Conduck
// CarPlayRecordingService.swift
//
// CarPlay multi-turn voice conversation. A PER-SESSION state machine: the audio
// session is activated ONCE at session start, held across every
// listen → STT → think → speak → re-listen turn, and deactivated EXACTLY ONCE
// on every terminal path (else the head unit stays locked in "call" state and
// the driver loses radio/nav).
//
// CarPlay gotcha verification checklist (each MUST be preserved):
//   g1.  `service.beginSession()` runs inside the `presentTemplate` completion —
//        SceneDelegate's `startSession` enforces; the first listen is async.
//   g2.  `INFOPLIST_KEY_UIApplicationSceneManifest_Generation = NO` +
//        hand-authored Info.plist — manager-owned.
//   g3.  Voice template presented MODALLY over a persistent list-picker root
//        (a "voice-as-root" template caused "End exits to the dashboard"):
//        SceneDelegate's `ensureVoicePresented` does `presentTemplate`,
//        `ensureVoiceDismissed` does `dismissTemplate` + deactivates audio IN
//        the dismiss completion. The picker root always exists → the app never
//        falls to the dashboard.
//   g4.  Single fixed 16 kHz mono Float32 tap format — `captureFixedFormat`;
//        `AVAudioConverter` adapts at encoder feed only.
//   g5.  `AVAudioConverter` input block signals `.noDataNow` NEVER `.endOfStream`.
//   g6.  Single `AVAudioEngine` + tap; no `AVAudioRecorder` in parallel.
//   g7.  `MLModelConfiguration.computeUnits` simulator-aware — inside
//        `EndOfSpeechDetector.loadManager()`.
//   g8.  Observe `AVAudioEngineConfigurationChange` AFTER `engine.start()`.
//   g9.  Single audio-session activation per SESSION;
//        never swap category mid-session.
//   g10. `.voiceChat` mode (not `.spokenAudio`) — `CarPlayAudioSession`.
//   g11. No `audio` in `UIBackgroundModes`. Complete replies use a background
//        session. Early speech and STT each request a short execution allowance.
//        Maps cuts off speech immediately, never replays the original request.
//   g12. Fixed acks speak the device-language DEFAULT voice
//        (`CarPlaySpeechService.selectVoice()`), never the user's picked
//        voice — they have no watchdog to replace a silent one. Picked-voice
//        trait filtering (`voiceTraits.contains`) lives in `AppleVoiceCatalog`.
//   g13. 15s cold-connect initial-silence guard + 30s follow-up zero-input
//        guard + 300s per-recording hard cap — below;
//        `Constants.carPlayInitialSilenceTimeout`,
//        `Constants.carPlayFollowUpSilenceTimeout`, `Constants.maxAudioDuration`.
//
// Session behavior:
// - PER-SESSION lifecycle: `beginSession()` / `endSession(reason:)`; audio
//   activate-once / deactivate-once across all turns.
// - Multi-turn loop: after a spoken reply, wait `carPlayHFPSettleDelay` (~300 ms
//   — skipping it crashes engine.start() with '!obj'), then auto re-arm the mic
//   for the follow-up.
// - Zero-input follow-up timeout (30s): mic re-armed but no corroborated speech
//   → classify the capture pipeline, then speak "Talk to you later." (healthy)
//   or a microphone-failure line (broken) and end the session.
// - Empty transcript / no-speech-detected: retry ONCE (speak the prompt, re-arm)
//   before ending — see `consecutiveEmptyTurns`.
// - Agent converse hop: STT success → append `user` turn (`sourceDevice
//   "carplay"`) + assemble priors → converse hop
//   (`CarPlayConverseUploader`). The agent turn is appended ONCE by the
//   converse delegate; the delegate routes the reply back here to speak (when
//   foreground + matching) or persist+sync only (unsolicited-audio guard).
// - CarPlay VAD preset: a higher threshold to reject road/cabin noise, and a
//   min-silence LONGER than the library default (1.5 s → 1.792 s felt) so a
//   driver can pause mid-thought without being endpointed.
// - Agent reply is the terminal spoken line (run through `ReplySanitizer.spoken`).
//
// TWO DESTINATIONS, one machine. `sessionDestination` decides what happens to a
// recording AFTER the tap stops; everything above that — one engine, one tap,
// one VAD, one audio activation — is shared:
// - `.chat` (`beginSession`) is the multi-turn loop above.
// - `.work` (`beginWorkNote`) is a ONE-SHOT note. THE WORDS ARE THE ARTIFACT:
//   the recording never reaches the desk. The compressed bytes are PARKED in
//   `PendingRetryStore` before the speech hop — device-local, never synced —
//   and the desk is written exactly once, by
//   `WorkVoiceCaptureCoordinator.publishTranscript`, after recognition. So a
//   refusal anywhere below the fork leaves the note parked on the phone with
//   nothing on the desk, and the spoken line says precisely that. A park the
//   store refuses does NOT end the lane: recognition still runs BEST EFFORT,
//   because a words card is durable in its own right and is the better
//   outcome than nothing. What a refused park changes is what may be destroyed
//   (the raw container file stays, as the last copy of the recording) and what
//   may be promised (no line may say the note is waiting on the phone). It
//   never re-arms, never registers as the converse-reply target, and never
//   touches a gateway ref, a conversation or `startConverseHop`.

#if os(iOS)
import Foundation
@preconcurrency import AVFoundation
import CarPlay
import UIKit
import os.log

/// Removes its NotificationCenter observer when released, so a service instance
/// dropped WITHOUT an explicit `teardown()` (an abrupt CarPlay drop can skip
/// `didDisconnect` entirely) cannot leak its observers into the default center.
/// The leak this closes is not cosmetic: a leaked route-change observer logs a
/// `state=nil` line per fire, and leaked interruption/media-reset handlers on a
/// still-referenced stale instance act on the SHARED `AVAudioSession` behind a
/// new session's back. NotificationCenter is thread-safe; removal from `deinit`
/// on any thread is documented-safe — which is also why the wrapper exists at
/// all: the `@Observable @MainActor` service itself cannot safely touch its
/// stored properties from a nonisolated `deinit`, so property release does the
/// work instead.
private final class NotificationToken: @unchecked Sendable {
    private let token: NSObjectProtocol
    init(_ token: NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
}

/// Where a CarPlay session's recordings go, chosen by the picker row the driver
/// tapped and fixed for the whole session.
///
/// A separate axis rather than a session state, because the two lanes share
/// every mechanism above the fork — one engine, one tap, one silence guard, one
/// audio activation — and differ only in what happens to the bytes afterwards.
/// It is deliberately NOT a mode the driver can switch mid-session: a sticky
/// mode's failure is a private thought reaching a gateway.
enum CarPlayCaptureDestination: Sendable, Equatable {
    /// The multi-turn conversation lane: STT, then the agent converse hop.
    case chat
    /// The one-shot Work lane: the recording is parked on the phone, the words
    /// become a desk card, and nothing reaches a gateway.
    case work
}

/// Orchestrates a CarPlay multi-turn voice conversation SESSION.
///
/// Session state machine:
/// ```
/// permissionBlocked ← (mic denied / undetermined at scene connect)
///
/// idle ──(beginSession / row tap)──▶ recording ◀──────────────┐
///                                       │                      │ re-arm
///   ┌── VAD silence ── 5-min cap ──     │                      │ (after
///   ▼                                   ▼                      │  HFP
/// processing ──▶ (background converse) ──▶ speaking ───────────┘  settle)
///   │                                       │
///   │ error                                 │ Stop (end) / silence-timeout (end)
///   ▼                                       ▼
/// idle  ◀───────────── endSession ──────────────  idle
/// ```
/// Every terminal path runs `endSession(...)` exactly once → on the foreground
/// path the scene observer dismisses the voice modal and deactivates audio IN
/// the dismiss completion (returning to the refreshed picker root); on the
/// background/disconnect path the audio session is deactivated DIRECTLY (no
/// dismiss completion fires while backgrounded). Either way: deactivated once.
@MainActor
@Observable
final class CarPlayRecordingService {
    // MARK: - State

    enum State: Equatable {
        case idle
        case recording
        case processing
        case speaking
        /// Mic-muted (call-style): the session is LIVE but the microphone is off
        /// and no silence timer runs, so a muted session is never dropped for
        /// silence. The voice modal stays presented on the "Muted" screen; the
        /// audio route is held. `unmute()` re-arms the mic. NOT `.idle` (which
        /// would dismiss the modal and end the session).
        case muted
        case error(message: String)
        case permissionBlocked(PermissionReason)

        enum PermissionReason: Equatable {
            case undetermined
            case denied
        }
    }

    var state: State = .idle

    /// Whether a multi-turn session is currently live. Drives the scene's
    /// "disable the picker list while a session is active" rule.
    private(set) var sessionActive = false

    /// Process-wide mirror of `sessionActive` (instances are per-CarPlay-scene;
    /// the notification tap has no scene handle). Consumed by
    /// `NotificationDelegate` (via `ReplyAutoSpeakDecider`) so an iOS
    /// notification-tap auto-speak never competes with a live CarPlay voice
    /// session's held audio route. Why a plain Bool mirror can't leak: every
    /// terminal path runs `endSession` exactly once (class invariant — see the
    /// state-machine doc above), and `beginSession`/`endSession` are the ONLY
    /// two mutation sites of either flag, so the mirror flips in lockstep with
    /// the instance flag.
    @MainActor static private(set) var anySessionActive = false

    private static func claimVoiceSession() {
        // Retire any phone speech (including pending synthesis) before
        // acquiring the car microphone. A late chunk cannot restart it.
        SpeechExclusivity.shared.claim(nil)
        anySessionActive = true
    }

    // MARK: - Voice control template

    private enum VoiceState {
        static let listening = "listening"
        static let processing = "processing"
        static let speaking = "speaking"
        static let muted = "muted"
        /// Shown while a Work note's words are being written to the desk — the
        /// one hop a driver waits through that is neither thinking nor
        /// replying. It is a
        /// TEMPLATE state only, with no matching `State` case: the session is
        /// still `.processing`, so the scene's state observer never fires and
        /// never repaints over it.
        static let saving = "saving"
    }

    @ObservationIgnored
    lazy var voiceControlTemplate: CPVoiceControlTemplate = {
        let listening = CPVoiceControlState(
            identifier: VoiceState.listening,
            titleVariants: [
                // xcstrings
                String(localized: "Listening", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                // xcstrings
                String(localized: "Speak now", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            ],
            image: nil,
            repeats: false
        )
        let processing = CPVoiceControlState(
            identifier: VoiceState.processing,
            // xcstrings
            titleVariants: [String(localized: "Thinking…", bundle: AppLocalization.bundle, locale: AppLocalization.locale)],
            image: nil,
            repeats: false
        )
        let speaking = CPVoiceControlState(
            identifier: VoiceState.speaking,
            // xcstrings
            titleVariants: [String(localized: "Replying", bundle: AppLocalization.bundle, locale: AppLocalization.locale)],
            image: nil,
            repeats: false
        )
        let muted = CPVoiceControlState(
            identifier: VoiceState.muted,
            // xcstrings
            titleVariants: [String(localized: "Muted", bundle: AppLocalization.bundle, locale: AppLocalization.locale)],
            image: nil,
            repeats: false
        )
        let saving = CPVoiceControlState(
            identifier: VoiceState.saving,
            // xcstrings
            titleVariants: [String(localized: "carplay.voice.saving.title", defaultValue: "Saving…", bundle: AppLocalization.bundle, locale: AppLocalization.locale)],
            image: nil,
            repeats: false
        )
        return CPVoiceControlTemplate(voiceControlStates: [listening, processing, speaking, muted, saving])
    }()

    // MARK: - Session state

    /// LOAD-BEARING invariant: `sessionActive`, `currentTurnToken`, and
    /// `isSceneActive` are mutated and read ONLY on the main actor with NO
    /// `await` between a flip and the guarded region that depends on it. The
    /// converse delegate's reply/error handlers re-check all three after their
    /// `@MainActor` hop, so the speak-or-sync decision stays race-free precisely
    /// because these flips are synchronous. Do not introduce a suspension point
    /// between flipping one of these and the code that relies on it.
    ///
    /// Monotonic per-turn token. Minted on each new recording; the converse
    /// delegate carries it so a STALE reply (the session moved on or ended)
    /// never speaks or re-arms — the stale-reply guard. `0` = no live turn.
    @ObservationIgnored private var currentTurnToken: UInt64 = 0
    @ObservationIgnored private var replyOwner = CarPlayConverseUploader.shared
    @ObservationIgnored private var awaitingReply = false
    @ObservationIgnored private var liveReply: CarPlayReplyStream?
    @ObservationIgnored private var startStream: CarPlayReplyStream.Start = { onFirstAudio, completion in
        CarPlaySpeechService.shared.beginAgentStream(onFirstAudio: onFirstAudio, completion: completion)
    }

    /// The turn whose reply audio ACTUALLY began (the speak path's
    /// `onFirstAudio`, which is wired to real playback start on every arm) —
    /// half of the heard predicate behind the aural read-marker in
    /// the reply completion. A completion that arrives WITHOUT this latch
    /// (stall-timeout settlement of a leg that never produced sound) must not
    /// mark the conversation read. Token-scoped, so a stale turn's latch can
    /// never vouch for a newer turn; cleared in `endSession` for hygiene.
    @ObservationIgnored private var replyAudioBeganToken: UInt64?

    /// The mint behind `currentTurnToken`, PROCESS-LIFETIME rather than
    /// per-instance. An instance of this service is constructed fresh on every
    /// `didConnect` and dropped on disconnect, while `CarPlayConverseUploader`
    /// is a process singleton whose pending-dispatch cancel claims are KEYED ON
    /// THIS TOKEN. A per-instance counter therefore restarted at 1 on each
    /// reconnect and re-minted tokens an earlier session had already spent:
    /// `endSession` marks its last token cancelled whether or not that turn is
    /// still live, so drive N+1's k-th turn drew a token drive N had already
    /// marked and was dropped before dispatch — no request, no spoken error,
    /// and a ledger row stored `cancelled` for a turn nobody cancelled.
    /// Monotonic across every session in the process, a token is minted at most
    /// once and a stale mark can never name a future turn.
    @MainActor private static var turnTokenCounter: UInt64 = 0

    /// The only mint site. Every token in the process comes from here, so the
    /// "never re-minted" property is one function's to keep.
    @MainActor static func mintTurnToken() -> UInt64 {
        turnTokenCounter &+= 1
        return turnTokenCounter
    }

    /// Tracks the single audio-session activation so deactivate runs EXACTLY
    /// ONCE per session, on whichever terminal path fires first.
    @ObservationIgnored private var audioActivated = false

    /// True only when the scene may initiate playback. Leaving the scene
    /// ends the voice session. An already dispatched reply may still save.
    @ObservationIgnored private(set) var isSceneActive = true

    /// Mic-mute state (call-style), per session. When `true` the microphone is
    /// off and the session holds passive on the `.muted` screen — no listening,
    /// no silence sign-off, audio route still held — until `unmute()`. Agent
    /// replies still speak (output is unaffected by a mic-mute). The scene reads
    /// this to label the Mute/Unmute button. Reset on every `endSession`.
    @ObservationIgnored private(set) var isMicMuted = false

    /// Where THIS session's recording goes. Set by whichever `begin…` the
    /// picker row called and reset to `.chat` on every `endSession`/`teardown`,
    /// so a Work note can never leak its destination into the next drive's
    /// conversation — the failure that matters here is a private thought
    /// reaching a gateway, so the safe value is the one that has to be asked
    /// for.
    ///
    /// Frozen into a local at the top of `processRecording`: every hop below it
    /// resumes after a suspension, and a session that ended and restarted under
    /// one of them must not re-aim a recording already in flight.
    @ObservationIgnored private var sessionDestination: CarPlayCaptureDestination = .chat

    /// The conversation this voice session is bound to (the scene's picker
    /// choice, or the fresh mint on the first turn of a "New voice chat").
    /// CarPlay session state is its own lane: it NEVER touches the shared
    /// per-device quick-capture pointer (implicit-only — a drive must not
    /// retarget the Action-Button/menu-bar thread). In-memory only, by design:
    /// the relaunch reply path rides the converse task metadata
    /// (`RemoteAgentBackgroundMetadata.conversationID`), and a relaunched
    /// process can't resume a live voice session anyway, so persisting this
    /// would buy nothing. Cleared on every `endSession` / `teardown`.
    @ObservationIgnored private(set) var sessionConversationID: UUID?

    /// The EFFECTIVE CarPlay default ref for this session (the scene's
    /// session-local override for this drive, else the iPhone's device-local
    /// default), captured at `beginSession`. The NEW-conversation mint in
    /// `startConverseHop` routes on THIS instead of reading the global default,
    /// so a CarPlay gateway switch is this-drive-only and never re-points the
    /// phone/iPad/Mac. Existing-conversation routing (reads `Conversation.backend`)
    /// ignores it. In-memory only; cleared on every `endSession` / `teardown`.
    @ObservationIgnored private(set) var sessionDefaultRef: RemoteAgentRef?

    /// The ref this session's turns ACTUALLY dispatch over — the conversation's
    /// bound gateway, which is `sessionDefaultRef` only on a fresh mint and is
    /// whatever `Conversation.backend` says when the picker resumed an existing
    /// thread. Recorded by `startConverseHop` the moment routing resolves, and
    /// read ONLY by `speakErrorAndEnd`, whose model arms must dispatch on the
    /// capabilities of the AI that failed rather than on the drive's default.
    /// Nil until the first turn routes → `.neutral` copy, which is the wording
    /// those arms already spoke. In-memory; cleared on `endSession` / `teardown`.
    @ObservationIgnored private var sessionBoundRef: RemoteAgentRef?

    /// Live "is the voice modal still presented?" query, injected by the scene
    /// delegate (reads `interfaceController.presentedTemplate`). The re-arm loop
    /// consults it before re-listening so it self-heals if the voice modal was
    /// dismissed by a path that didn't end the session (the SDK's modal
    /// lifecycle on `CPVoiceControlTemplate` is empirically unreliable — see
    /// the scene's `templateDidDisappear`). Nil → assume presented (treat the
    /// missing wiring as a no-op, never as "modal gone").
    @ObservationIgnored var isVoiceModalPresented: (@MainActor () -> Bool)?

    /// Fired when the microphone could not be started at all (activation
    /// failure, capture-file/VAD setup failure, or engine-start retry
    /// exhaustion) and the scene is still active. It is the scene's ONLY
    /// signal for these ends, because their sessions end SILENTLY by doctrine
    /// (speaking over a wedged audio session is what escalates a recoverable
    /// start failure into a `mediaserverd` teardown + CarPlay-scene drop) AND
    /// their `endSession` cannot reach the state observer: the listen never
    /// left `.idle`, so the closing `state = .idle` is an equal assignment
    /// `@Observable` does not publish. The scene therefore owns both halves —
    /// raise the one-shot picker hint AND run the end's normal
    /// dismiss-then-refresh — see `endSilentlyAfterCaptureStartFailure`, which
    /// is the only caller and fires this AFTER the teardown. Display copy
    /// lives in the scene layer. Nil wiring is a no-op.
    @ObservationIgnored var onCaptureStartFailed: (@MainActor () -> Void)?

    // MARK: - Recording state

    private var captureEngine: AVAudioEngine?
    private var captureFile: AVAudioFile?
    private var recordingURL: URL?
    private var recordingStartedAt: Date?
    private var recordingMaxDurationTimer: Timer?
    private var initialSilenceTimer: Timer?
    private var endOfSpeechDetector: EndOfSpeechDetector?
    private var engineConfigChangeObserver: NotificationToken?

    /// Capture-pipeline counters for the CURRENT listen. Rebuilt per listen and
    /// re-epoched whenever the tap is reinstalled, so a no-speech verdict
    /// describes the pipeline as it is now and not as it was before an engine
    /// reconfiguration. Written from the tap thread and the VAD task; read here.
    @ObservationIgnored private var healthCollector = CapturePipelineHealthCollector()

    /// Generation token for the no-speech timer, bumped on every arm and on
    /// every invalidate.
    ///
    /// LOAD-BEARING against a race that `Timer.invalidate()` cannot win. The
    /// timer's closure does not act directly — it enqueues a main-actor task —
    /// and once that closure has fired, invalidating the `Timer` no longer
    /// revokes the task already sitting in the queue. So corroborated speech
    /// could cancel the timer and STILL lose to a queued timeout that ends the
    /// session under it. The handler checks its generation against this before
    /// deciding anything; a stale task finds a bumped value and returns.
    @ObservationIgnored private var silenceTimerGeneration: UInt64 = 0

    /// Whether the current listen has seen CORROBORATED speech (two consecutive
    /// qualifying chunks — see `SpeechCorroborationGate`). The second half of
    /// the no-speech timeout's guard, and the thing an already-queued timeout
    /// task has no other way to learn. Reset at the start of every listen.
    @ObservationIgnored private var didCorroborateSpeechThisListen = false

    /// Monotonic listen counter, bumped on every `startListening`.
    ///
    /// Distinct from `currentTurnToken` and NOT interchangeable with it: the
    /// turn token is minted only after a non-empty transcript has been stored
    /// and history assembled, so during the STT hop it is either zero or still
    /// names the PRECEDING turn. Anything that has to survive an `await` on the
    /// capture→STT→retry path checks this instead — otherwise a slow STT
    /// response landing after End and a fresh session could re-arm or kill the
    /// wrong session.
    @ObservationIgnored private var listenAttemptID: UInt64 = 0

    /// Empty transcripts in a row in this session. Reset on session start and on
    /// any non-empty transcript; drives `CarPlayEmptyTurnPolicy`.
    @ObservationIgnored private var consecutiveEmptyTurns = 0

    /// `true` while a `startListening` call is between its first statement and
    /// its commit. Together with the `state != .recording` half of the same
    /// guard this is what holds the session to ONE engine and ONE tap (g6): the
    /// flag covers a listen that is still spinning up, the state check covers
    /// one that is already live. Neither alone is enough, because `state` only
    /// becomes `.recording` at the very end of a setup that suspends several
    /// times.
    @ObservationIgnored private var isArmingListen = false

    /// g4. Fixed capture format — 16 kHz mono Float32.
    private static let captureFixedFormat: AVAudioFormat = {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ) else {
            fatalError("AVAudioFormat 16 kHz mono Float32 unavailable")
        }
        return format
    }()

    nonisolated private static let log = Logger(subsystem: Constants.identityNamespace, category: "CarPlayCapture")

    /// Second logger on the detector's own category, used ONLY for the
    /// VAD-shaped half of a no-speech verdict. Keeping those lines under
    /// `CarPlayVAD` means a device log capture filtered to that category shows
    /// the probability stream and the verdict about it together.
    ///
    /// Named `logVAD`, not `vadLog`: `LoggingPrivacyDriftGuardTests` finds a log
    /// emit by a handle whose name STARTS with `log`/`logger` at an identifier
    /// boundary, so a handle named the other way round is invisible to the
    /// privacy guard and every statement written on it would escape the
    /// no-sensitive-values rule.
    nonisolated private static let logVAD = Logger(subsystem: Constants.identityNamespace, category: "CarPlayVAD")

    /// One-line audio diagnostic for a failed `configureAndActivate()` /
    /// `engine.start()` — surfaces the real OSStatus (the start-failure path now
    /// ends the session SILENTLY rather than speaking over a wedged session), so
    /// a sim/head-unit run can distinguish a wrong-thread start, a route/HFP
    /// refusal (FourCC 'nope' 1852797029), and a genuine session-config error.
    /// Device-audio facts ONLY (never audio / transcript / URL / token).
    nonisolated private static func audioDiag(_ error: Error) -> String {
        let ns = error as NSError
        let s = AVAudioSession.sharedInstance()
        let inputs = s.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ",")
        return "domain=\(ns.domain) code=\(ns.code) main=\(Thread.isMainThread) "
            + "cat=\(s.category.rawValue) mode=\(s.mode.rawValue) "
            + "inputAvailable=\(s.isInputAvailable) inputs=[\(inputs)]"
    }

    // MARK: - System hooks

    /// Short background task for the STT hop only. A streaming converse
    /// owns its execution allowance separately through persistence.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var interruptionObserver: NotificationToken?
    /// DIAGNOSTIC (CarPlay dashboard-fall investigation): observes audio
    /// route changes so we can see whether a route renegotiation fires right
    /// before a `sceneWillResignActive`. Log-only — no behavior change.
    private var routeChangeObserver: NotificationToken?

    /// Observes `mediaServicesWereResetNotification`. When `mediaserverd` is torn
    /// down (the `Connection invalidated` / `IPCAUClient can't connect` cascade
    /// a failed `engine.start()` can trigger on CarPlay), EVERY audio object is
    /// invalid; Apple requires disposing + recreating them before reuse.
    private var mediaResetObserver: NotificationToken?

    // MARK: - Init / deinit

    init() {
        setupInterruptionObserver()
        setupRouteChangeObserver()
        setupMediaResetObserver()
        refreshPermission()
    }

    #if CONDUCK_TESTING
    // A simulator test observes the request for a fixed voice announcement
    // without activating the head unit, microphone or system synthesizer.
    @ObservationIgnored private(set) var announcementForTesting: String?
    @ObservationIgnored private var simulatedVoiceSession = false
    /// Exercise the live reply transition without activating the microphone.
    init(
        awaitingReplyForTesting token: UInt64,
        owner: CarPlayConverseUploader = .shared,
        startStream: CarPlayReplyStream.Start? = nil
    ) {
        simulatedVoiceSession = true
        replyOwner = owner
        if let startStream { self.startStream = startStream }
        awaitingReply = true
        state = .processing
        currentTurnToken = token
        sessionActive = true
        Self.claimVoiceSession()
    }
    #endif

    /// Explicit teardown from the scene delegate's `didDisconnect` (and, since
    /// abrupt drops can skip that callback, defensively from the next
    /// `didConnect` and from `sceneDidDisconnect`). Idempotent. Observer
    /// removal is release-driven (`NotificationToken`), so nil-ing here keeps
    /// the orderly-path timing while an un-torn-down instance still cannot
    /// leak its registrations.
    func teardown() {
        interruptionObserver = nil
        routeChangeObserver = nil
        mediaResetObserver = nil
        // Ensure the session is fully torn down. The scene is disconnecting, so
        // no dismiss completion will fire — free the audio session DIRECTLY
        // (idempotent; deactivate-exactly-once preserved).
        if sessionActive {
            endSession(speak: nil)
        }
        deactivateAudioSession()
        endBackgroundTask()
        invalidateTimers()
        tearDownCapture()
        replyOwner.setActiveService(nil)
        // Belt-and-braces: `endSession` above already cleared these when a session
        // was live; this covers a disconnect with no live session (idempotent).
        sessionConversationID = nil
        sessionDefaultRef = nil
        sessionBoundRef = nil
        sessionDestination = .chat
    }

    // MARK: - Permission

    func refreshPermission() {
        let status = AVAudioApplication.shared.recordPermission
        switch status {
        case .granted:
            if case .permissionBlocked = state {
                state = .idle
            }
        case .denied:
            state = .permissionBlocked(.denied)
        case .undetermined:
            state = .permissionBlocked(.undetermined)
        @unknown default:
            state = .permissionBlocked(.denied)
        }
    }

    // MARK: - Scene activity (drives the unsolicited-audio guard)

    /// Revoke all playback authority immediately, including speech already
    /// playing. A switch to Maps is not the driver's End button. Allow the
    /// original dispatched request to finish and save in silence.
    func setSceneActive(_ active: Bool) {
        isSceneActive = active
        if !active {
            if sessionActive {
                endSession(speak: nil, keepDispatched: true)
            } else if state == .speaking {
                // A fixed sign-off can still be playing after session end.
                CarPlaySpeechService.shared.cancel()
                state = .idle
            }
            // Background path: no dismiss completion will fire (the scene is
            // backgrounded and may have torn the modal down), so free the audio
            // session DIRECTLY here. Idempotent — a later dismiss-completion
            // call is a safe no-op; this keeps "deactivate exactly once".
            deactivateAudioSession()
        }
    }

    // MARK: - Public API — session lifecycle

    /// Begin a new multi-turn session. Activates the audio session ONCE,
    /// registers as the converse-reply speak target, and starts the first
    /// listen. No-op unless `.idle`. `conversationID` is the scene picker's
    /// choice (nil = "New voice chat" → the first turn mints fresh on
    /// `defaultRef`); it seeds the in-memory session lane — see
    /// `sessionConversationID`.
    ///
    /// `defaultRef` is the EFFECTIVE CarPlay ref the scene resolved (its
    /// session-local override for this drive, else the iPhone's device-local
    /// default). Stashed on the service so a NEW-conversation mint uses it
    /// instead of reading the global default — so a CarPlay gateway switch
    /// stays in-car and never re-points the phone/iPad/Mac. Existing-conversation
    /// routing (reads `Conversation.backend`) ignores it. Cleared on `endSession`.
    func beginSession(conversationID: UUID?, defaultRef: RemoteAgentRef) {
        guard state == .idle, !sessionActive else { return }
        sessionDestination = .chat
        sessionConversationID = conversationID
        sessionDefaultRef = defaultRef
        sessionActive = true
        // Fresh session, fresh empty-turn budget: the retry-once rule counts
        // within a session, never across drives.
        consecutiveEmptyTurns = 0
        // Keep the process-wide mirror in lockstep (see `anySessionActive`).
        Self.claimVoiceSession()
        replyOwner.setActiveService(self)
        Task { await startListening(isFollowUp: false) }
    }

    /// Begin a ONE-SHOT Work note. `beginSession` minus everything a gateway
    /// needs — no conversation binding, no effective ref, no registration as
    /// the converse-reply target — because nothing on this lane is ever
    /// dispatched: the words become a card on the person's own desk, and the
    /// recording that carried them never leaves the phone.
    ///
    /// Registering as the converse-reply target is the omission that matters
    /// most. `setActiveService(self)` is what routes a background reply into
    /// this service to be SPOKEN; a Work session that claimed it would let an
    /// unrelated drive's late reply read itself out over a private note.
    ///
    /// The audio-race contract (g1) is the caller's, exactly as it is for
    /// `beginSession`: the scene calls this INSIDE the `presentTemplate`
    /// completion.
    func beginWorkNote() {
        guard state == .idle, !sessionActive else { return }
        sessionDestination = .work
        sessionActive = true
        // The empty-turn budget is reset for symmetry with `beginSession`, not
        // because this lane spends it: a Work note never re-arms, so the policy
        // is never consulted. Leaving a stale count behind would still be a
        // trap for the next Chat session on this instance.
        consecutiveEmptyTurns = 0
        // Keep the process-wide mirror in lockstep (see `anySessionActive`) —
        // the audio route is held here exactly as it is for a chat, so a
        // notification-tap auto-speak must stand down for a Work note too.
        Self.claimVoiceSession()
        Task { await startListening(isFollowUp: false) }
    }

    /// Driver tapped the stable "End" button — end the session in ANY state.
    /// Cancels any in-flight TTS first, then runs the deactivate-once teardown
    /// (`endSession` guards on `sessionActive`, so this is safe in recording /
    /// processing / speaking and a no-op when no session is live). No TTS.
    func endFromButton() {
        if sessionActive {
            endSession(speak: nil)
        } else if state == .speaking {
            // End can also interrupt a fixed sign-off, whose session
            // already ended. Do not rely on a late synthesizer callback
            // to dismiss it or let one dismiss the next voice session.
            CarPlaySpeechService.shared.cancel()
            state = .idle
        }
    }

    /// The system can remove the voice template before the scene resigns
    /// active. Only an explicit End stops an already dispatched request.
    func voiceModalDisappeared() {
        endSession(speak: nil, keepDispatched: true)
    }

    /// Driver tapped the stable "Mute" / "Unmute" button — mic-mute, call-style.
    /// The scene delegate reads `isMicMuted` after this returns to label/icon the
    /// button.
    func toggleMute() {
        if isMicMuted {
            unmute()
        } else {
            mute()
        }
    }

    /// Mute the MICROPHONE: stop listening and hold the session passive. Cancels
    /// the silence timer so a muted session is NEVER signed off for not talking
    /// (the bug a TTS-mute caused). The audio route stays held (call-style) — we
    /// stop the capture engine, not the session — so `unmute()` re-arms without a
    /// re-activation race. Agent replies in flight still land + speak (output is
    /// unaffected); the speak-completion routes to `.muted` instead of re-arming.
    private func mute() {
        guard sessionActive, !isMicMuted else { return }
        isMicMuted = true
        // Never drop a muted session for silence.
        invalidateTimers()
        if state == .recording {
            // We were listening — stop the mic now and discard the partial. Keep
            // the audio session ACTIVE (route held); mute toggles capture only.
            tearDownCapture()
            // Delete the orphaned partial-capture temp file (audio cleanup —
            // every discard path removes it; mute-while-recording must too).
            if let url = recordingURL {
                try? FileManager.default.removeItem(at: url)
            }
            recordingStartedAt = nil
            recordingURL = nil
            state = .muted
            voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.muted)
        }
        // If `.processing` / `.speaking`: leave state as-is so the in-flight reply
        // still lands + speaks; its speak-completion sees `isMicMuted` and parks
        // on `.muted` rather than re-arming.
    }

    /// Unmute: resume listening. The audio session was held active across the
    /// mute, so `reArmAfterSettle` re-arms the engine (with the modal-presence
    /// self-heal + HFP settle) without re-activating the session.
    ///
    /// The re-arm happens ONLY from the parked `.muted` state. Muting does not
    /// interrupt a reply or a retry prompt — those keep playing and park on
    /// `.muted` in their own completion — so if this is reached while
    /// `.speaking` or `.processing` is still live, that flow already owns the
    /// single re-arm. Launching one here as well would start capture before the
    /// speech finished and then leave a SECOND listener running behind it when
    /// the completion did its own re-arm.
    private func unmute() {
        guard sessionActive, isMicMuted else { return }
        isMicMuted = false
        guard state == .muted else { return }
        Task { await reArmAfterSettle() }
    }

    // MARK: - Listen

    /// g6/g4/g8. Build the single capture engine + tap + VAD, start the
    /// engine, transition to `.recording`. `isFollowUp` selects the silence
    /// guard: the cold-connect first listen uses
    /// `Constants.carPlayInitialSilenceTimeout` (15 s); a re-armed follow-up
    /// uses `Constants.carPlayFollowUpSilenceTimeout` (20 s). Either expiry runs
    /// the same classify-then-sign-off path.
    private func startListening(isFollowUp: Bool) async {
        guard sessionActive else { return }

        // EXACTLY ONE listen may be arming or live at a time. Everything below
        // suspends — the cold-start settle, the VAD model load, the engine retry
        // — and `state` does not become `.recording` until the commit at the
        // bottom, so two re-arms started moments apart (mute→unmute→mute→unmute
        // is enough, and the button has no debounce) would otherwise BOTH run to
        // completion. The second commit would overwrite `captureEngine`,
        // `captureFile`, `endOfSpeechDetector` and the reconfig observer without
        // tearing the first set down, leaving a second engine and a second input
        // tap live on the HFP route — the g6 violation behind the 'obj'/'nope'
        // wedges. A rejected duplicate deliberately returns BEFORE the
        // `listenAttemptID` bump: the listen already in flight stays the current
        // one.
        guard !isArmingListen, state != .recording else { return }
        isArmingListen = true
        defer { isArmingListen = false }

        // Bump FIRST, before any suspension point: everything downstream that
        // has to survive an `await` compares against this, and an attempt that
        // bails out below has still correctly invalidated its predecessor.
        listenAttemptID &+= 1
        didCorroborateSpeechThisListen = false
        healthCollector = CapturePipelineHealthCollector()

        // THE STARTUP GENERATION, taken here and carried to every resumed path
        // below. `sessionActive` alone answers "is SOME session live", never
        // "is this startup still the one that session is waiting for" — and the
        // two come apart because `isArmingListen` is a process latch, not a
        // session one. An End landing inside `detector.start()` or the engine
        // retry bumps the lineage; a Work note started right after is turned
        // away at that latch; and this startup then resumes into a session that
        // never asked for it. Committing there installs a running engine whose
        // detector callbacks carry an invalidated id, so the driver's speech
        // never endpoints; failing there ends the note they just started.
        let attemptID = listenAttemptID

        // Activate the audio session ONCE for the whole session (idempotent if
        // a route renegotiation already re-activated it).
        var didActivateNow = false
        if !audioActivated {
            do {
                try CarPlayAudioSession.configureAndActivate()
                audioActivated = true
                didActivateNow = true
            } catch {
                Self.log.error("CarPlay configureAndActivate failed: \(Self.audioDiag(error), privacy: .public)")
                // End SILENTLY (no error TTS): there is no usable session to
                // speak on, and speaking over a half-activated session is what
                // escalates a recoverable start failure into a `mediaserverd`
                // teardown + CarPlay-scene drop. The picker hint — and the
                // modal dismiss that has to go with it — is the feedback
                // instead: see `endSilentlyAfterCaptureStartFailure`.
                endSilentlyAfterCaptureStartFailure()
                return
            }
        }

        // First listen of a session: let the HFP/route context settle before
        // starting the engine. A COLD cross-session start (the prior session's
        // `setActive(false, .notifyOthersOnDeactivation)` tore the HFP route
        // down) reacquires RemoteIO from scratch and needs a LONGER settle than
        // the in-session re-arm — `engine.start()` is otherwise refused with
        // FourCC 'nope' (1852797029). The re-arm path (`reArmAfterSettle`) keeps
        // the shorter `carPlayHFPSettleDelay`; either shortfall is also caught by
        // the retry/recovery below.
        if didActivateNow {
            try? await Task.sleep(for: .seconds(Constants.carPlayColdStartSettleDelay))
            guard isCurrentListen(attemptID) else {
                handOnArmingSlotAfterAbandonedStartup()
                return
            }
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("carplay_\(UUID().uuidString).caf")

        // The capture file + VAD detector are built ONCE and REUSED across engine
        // retries — the VAD model load is costly, and the engine is the only part
        // the RemoteIO race kills. Any failure here ends the session SILENTLY
        // (same reasoning as the activation catch above).
        let fixedFormat = Self.captureFixedFormat
        let captureFile: AVAudioFile
        do {
            captureFile = try AVAudioFile(
                forWriting: url,
                settings: fixedFormat.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        } catch {
            endSilentlyAfterCaptureStartFailure()
            return
        }

        // CarPlay VAD preset: a higher threshold to reject road/cabin noise and
        // a min-silence long enough that a driver can pause mid-thought.
        let health = healthCollector
        let detector = EndOfSpeechDetector(
            threshold: Constants.carPlayVADThreshold,
            minSilence: Constants.carPlayVADMinSilence,
            health: health,
            onSpeechStart: { [weak self] in
                // Fires on CORROBORATED speech only. Bumping the generation
                // here is what disarms a timeout task that has already been
                // enqueued — invalidating the `Timer` alone cannot.
                //
                // The attempt check keeps a detector whose teardown raced its
                // last main-actor hop from vouching for the listen that
                // replaced it.
                guard let self, self.listenAttemptID == attemptID else { return }
                self.didCorroborateSpeechThisListen = true
                self.invalidateSilenceTimer()
            },
            onEndOfSpeech: { [weak self] in
                // Same attempt check as above: a superseded detector must not
                // endpoint the listen that replaced it.
                guard let self, self.listenAttemptID == attemptID,
                      self.state == .recording else { return }
                Task { await self.endRecordingForUpload() }
            }
        )
        do {
            try await detector.start()
        } catch {
            try? FileManager.default.removeItem(at: url)
            // A model load that fails AFTER this startup was superseded reports
            // nobody's failure: `endSilentlyAfterCaptureStartFailure` asks only
            // `sessionActive`, so it would end the session started in the
            // meantime and paint the picker's "Mic couldn't start" hint over a
            // note that was recording fine.
            guard isCurrentListen(attemptID) else {
                handOnArmingSlotAfterAbandonedStartup()
                return
            }
            endSilentlyAfterCaptureStartFailure()
            return
        }

        // Build + start the capture engine with bounded recover-and-retry, then
        // commit instance state only on success. On final failure end SILENTLY —
        // the retry path NEVER speaks an error over a wedged session.
        guard let engine = await startCaptureEngineWithRetry(
            captureFile: captureFile,
            fixedFormat: fixedFormat,
            detector: detector,
            health: health
        ) else {
            detector.stop()
            try? FileManager.default.removeItem(at: url)
            // Recovery may have ended the session (End / disconnect mid-retry) —
            // only end here if THIS startup is still the one the live session is
            // waiting for (the shared terminal re-checks `sessionActive`; the
            // explicit test is kept because THIS is the site where recovery can
            // have raced us, and a bare `sessionActive` would report this
            // failure against whatever session replaced ours).
            if isCurrentListen(attemptID) {
                endSilentlyAfterCaptureStartFailure()
            } else {
                handOnArmingSlotAfterAbandonedStartup()
            }
            return
        }

        // The retry call above is a suspension point: End / backgrounding /
        // templateDidDisappear can have ended the session while the engine was
        // (successfully) starting. Committing then would put a RUNNING engine
        // and a live input tap on a dead session — `endSession` already ran
        // (guarded on `sessionActive`, so it never re-runs) and `teardown()`
        // won't fire until disconnect, so nothing would ever stop the engine
        // holding the HFP input: the persistent-'nope' wedge that survives
        // until a device reboot. Discard everything instead. No state change —
        // the terminal path already drove `state` to `.idle` — and no
        // deactivate here (the session end that raced us owns the
        // deactivate-once).
        //
        // ASKED OF THE GENERATION, not of `sessionActive`: a session that
        // replaced ours is live, so the bare flag would commit this engine and
        // this detector onto it — and the detector's callbacks carry OUR
        // invalidated id, so the driver could speak into a running microphone
        // that never endpoints.
        guard isCurrentListen(attemptID) else {
            Self.log.info("CarPlay listen abort: startup superseded during engine start — discarding running engine")
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            detector.stop()
            try? FileManager.default.removeItem(at: url)
            handOnArmingSlotAfterAbandonedStartup()
            return
        }

        // A Mute that landed WHILE this listen was spinning up. `mute()` could
        // not stop a capture that did not exist yet (its teardown arm runs only
        // from `.recording`), so without this the commit below would start the
        // microphone and arm a silence timer behind a button reading "Unmute" —
        // a live mic on a session the driver believes is muted, and then a
        // muted session signed off for silence, which D6 forbids. Park on
        // `.muted` instead: `unmute()` re-arms from there, and only from there.
        guard !isMicMuted else {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            detector.stop()
            try? FileManager.default.removeItem(at: url)
            state = .muted
            voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.muted)
            return
        }

        // g8: observe reconfig only AFTER a successful start, on the engine
        // that actually started.
        engineConfigChangeObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil,
            using: { [weak self] _ in
                Task { @MainActor in
                    self?.handleEngineConfigurationChange()
                }
            }
        ))

        self.captureEngine = engine
        self.captureFile = captureFile
        self.endOfSpeechDetector = detector
        self.recordingURL = url
        self.recordingStartedAt = Date()
        state = .recording
        scheduleMaxDurationTimer()
        scheduleSilenceTimer(isFollowUp: isFollowUp)
    }

    /// Terminal path for a listen that FAILED BEFORE `.recording`: end the
    /// session silently, then TELL the scene it ended.
    ///
    /// The notification is not a nicety, and its position after the teardown is
    /// the whole point. `endSession` normally reaches the scene through
    /// `state = .idle` — but a listen that never reached `.recording` leaves
    /// `state` already `.idle`, and `@Observable` publishes nothing for an
    /// equal assignment, so the scene's state observer never fires. Left to
    /// that assignment alone the voice modal stays presented over a DEAD
    /// session whose "End" button is already a no-op (`endSession` guards on
    /// `sessionActive`, which this call just cleared), the audio session is
    /// never deactivated in the dismiss completion, and the one-shot
    /// "Mic couldn't start" hint is never rendered. So `onCaptureStartFailed`
    /// fires AFTER the teardown and carries both jobs: raise the hint AND
    /// finish the end. Firing it after costs the ordering nothing on the
    /// re-arm path, where `state` really does change: that observation is
    /// delivered on a main-actor hop, so its refresh still sees the flag.
    ///
    /// Gated on the scene being foreground and the voice modal still being up:
    /// a start aborted because the DRIVER dismissed the modal is not a
    /// microphone failure, and "Mic couldn't start" would be a false
    /// accusation — while a genuine start failure always still has the modal
    /// presented (g1). The `sessionActive` guard keeps a start that lost its
    /// session mid-`await` (End / disconnect) from accusing the microphone of
    /// a failure the driver caused: that end owns its own scene transition.
    private func endSilentlyAfterCaptureStartFailure() {
        guard sessionActive else { return }
        let shouldNotifyScene = isSceneActive && (isVoiceModalPresented?() ?? true)
        endSession(speak: nil)
        if shouldNotifyScene { onCaptureStartFailed?() }
    }

    /// Build a fresh `AVAudioEngine`, install the capture tap, and `start()` it —
    /// retrying with escalating recovery when the start is refused by the CarPlay
    /// HFP RemoteIO reacquisition race (FourCC 'nope' 1852797029, and the related
    /// '!obj'/'!int' route refusals). Returns the running engine, or nil once the
    /// attempt budget is exhausted — the caller then ends the session SILENTLY,
    /// because speaking the error over a wedged session is exactly what drops the
    /// CarPlay scene (`mediaserverd` `Connection invalidated`).
    ///
    /// Escalation: attempt 0 uses the settle the caller already applied; attempts
    /// 1+ do a HARD recovery — an internal deactivate (NO `.notifyOthersOnDeactivation`
    /// — see `CarPlayAudioSession.deactivateForRecovery`) + reactivate + settle —
    /// to clear the wedged `mediaserverd`/RemoteIO connection the failed start
    /// left behind. (A soft config re-assert does NOT clear it: the failing-trace
    /// gap was ~33 s, so the cross-session refusal is a wedged-state problem, not
    /// a wait-time one — only a deactivate/reactivate cycle recovers it.) `guard
    /// sessionActive` between awaits so an End / disconnect mid-recovery bails
    /// cleanly. The `captureFile` + `detector` are reused across attempts (each
    /// attempt builds its own engine + tap).
    private func startCaptureEngineWithRetry(
        captureFile: AVAudioFile,
        fixedFormat: AVAudioFormat,
        detector: EndOfSpeechDetector,
        health: CapturePipelineHealthCollector
    ) async -> AVAudioEngine? {
        let maxAttempts = 3
        for attempt in 0..<maxAttempts {
            guard sessionActive else {
                Self.log.info("CarPlay engine retry abort (attempt \(attempt, privacy: .public)): session ended")
                return nil
            }

            if attempt >= 1 {
                // Self-heal, same reasoning as `reArmAfterSettle`:
                // `templateDidDisappear` is empirically unreliable, so the
                // modal can be gone while `sessionActive` is still (briefly)
                // true. Recovering a mic for a screen that no longer exists
                // only churns deactivate/reactivate against a collapsing
                // scene. Attempt 0 never checks this — g1 guarantees the modal
                // is fully presented before `beginSession` runs.
                guard isVoiceModalPresented?() ?? true else {
                    Self.log.info("CarPlay engine retry abort (attempt \(attempt, privacy: .public)): voice modal gone")
                    return nil
                }
                // Hard recovery: internal deactivate (no notify-others) +
                // reactivate to clear a wedged RemoteIO/`mediaserverd` connection.
                // `audioActivated` deliberately stays TRUE across the whole cycle:
                // it gates the owed TERMINAL release (`.notifyOthersOnDeactivation`),
                // NOT the transient internal active/inactive state. If the
                // reactivate below throws (session left inactive), keeping it true
                // ensures the terminal `deactivateAudioSession()` still fires its
                // notify-others release so ducked apps resume — else the head unit
                // can stay wedged (the radio/nav-stuck mode the deactivate-once
                // invariant guards). A redundant `setActive(false)` on an
                // already-inactive session there is a benign, logged no-op.
                Self.log.info("CarPlay hard recovery begin (attempt \(attempt, privacy: .public)): deactivate/reactivate cycle")
                do {
                    try CarPlayAudioSession.deactivateForRecovery()
                } catch {
                    // Swallowed on purpose (behavior unchanged from `try?`) —
                    // the reactivate below is the recovery's real gate; this
                    // line just stops the deactivate half failing invisibly.
                    Self.log.error("CarPlay deactivateForRecovery failed (attempt \(attempt, privacy: .public)): \(Self.audioDiag(error), privacy: .public)")
                }
                try? await Task.sleep(for: .seconds(Constants.carPlayColdStartSettleDelay))
                guard sessionActive else {
                    Self.log.info("CarPlay engine retry abort (attempt \(attempt, privacy: .public)): session ended during recovery settle")
                    return nil
                }
                do {
                    try CarPlayAudioSession.configureAndActivate()
                    Self.log.info("CarPlay recovery re-activate OK (attempt \(attempt, privacy: .public))")
                } catch {
                    Self.log.error("CarPlay recovery re-activate failed (attempt \(attempt, privacy: .public)): \(Self.audioDiag(error), privacy: .public)")
                    continue
                }
                try? await Task.sleep(for: .seconds(Constants.carPlayColdStartSettleDelay))
                guard sessionActive else {
                    Self.log.info("CarPlay engine retry abort (attempt \(attempt, privacy: .public)): session ended after recovery re-activate")
                    return nil
                }
            }

            let engine = AVAudioEngine()
            let nativeFormat = engine.inputNode.outputFormat(forBus: 0)
            guard nativeFormat.sampleRate > 0, nativeFormat.channelCount > 0 else {
                Self.log.error("CarPlay degenerate input format (attempt \(attempt, privacy: .public))")
                continue
            }
            guard Self.installCaptureTap(
                engine: engine,
                inputFormat: nativeFormat,
                fixedFormat: fixedFormat,
                captureFile: captureFile,
                detector: detector,
                health: health
            ) else {
                continue
            }
            do {
                engine.prepare()
                try engine.start()
                let session = AVAudioSession.sharedInstance()
                Self.log.info("CarPlay engine.start OK (attempt \(attempt, privacy: .public)); main=\(Thread.isMainThread, privacy: .public) inputs=[\(session.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ","), privacy: .public)]")
                return engine
            } catch {
                Self.log.error("CarPlay engine.start failed (attempt \(attempt, privacy: .public)): \(Self.audioDiag(error), privacy: .public)")
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
            }
        }
        Self.log.error("CarPlay engine.start exhausted \(maxAttempts, privacy: .public) attempts; ending session silently")
        return nil
    }

    /// Arm the no-speech guard. First listen → `carPlayInitialSilenceTimeout`
    /// (15 s); follow-up → `carPlayFollowUpSilenceTimeout` (20 s). Both expiries
    /// run `handleSilenceTimeout`, which decides what to say on the way out.
    ///
    /// Single-slot ownership is preserved: one `initialSilenceTimer` at a time,
    /// invalidated before the new one is armed. `.common` run-loop mode (the
    /// mode the Watch and the in-app recorder already use) so the timer keeps
    /// firing while the run loop is in a tracking mode.
    private func scheduleSilenceTimer(isFollowUp: Bool) {
        invalidateSilenceTimer()
        let timeout = isFollowUp
            ? Constants.carPlayFollowUpSilenceTimeout
            : Constants.carPlayInitialSilenceTimeout
        let generation = silenceTimerGeneration
        let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.handleSilenceTimeout(
                    generation: generation,
                    isFollowUp: isFollowUp,
                    graceUsed: false
                )
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        initialSilenceTimer = timer
    }

    /// Drop the no-speech timer AND disarm any timeout task it already
    /// enqueued. Both halves are needed — see `silenceTimerGeneration`.
    private func invalidateSilenceTimer() {
        initialSilenceTimer?.invalidate()
        initialSilenceTimer = nil
        silenceTimerGeneration &+= 1
    }

    /// The no-speech window closed. Decide whether the driver was quiet or the
    /// capture pipeline is broken, then end the session saying so.
    ///
    /// `graceUsed` marks the one-chunk deferral described below, so the grace
    /// can never chain.
    private func handleSilenceTimeout(generation: UInt64, isFollowUp: Bool, graceUsed: Bool) {
        guard state == .recording else { return }
        // A task enqueued by a timer that has since been superseded or
        // cancelled. This is the check `Timer.invalidate()` cannot perform.
        guard generation == silenceTimerGeneration else { return }
        guard !didCorroborateSpeechThisListen else { return }

        let counters = healthCollector.snapshot()
        // The same question asked of the VAD task's own record. The task
        // publishes corroboration into the collector BEFORE it hops to the main
        // actor to set the flag above, and that hop can be overtaken by a
        // timeout task already sitting in this queue — so a listen can be
        // corroborated while the main actor still believes nothing was said.
        // Without this check the driver is signed off mid-word at exactly the
        // boundary the grace below exists to protect.
        guard !counters.didCorroborateSpeech else { return }

        // Expiry-boundary grace. A qualifying chunk is on the board but has not
        // yet been corroborated by a second one, which means speech may have
        // started a fraction of a second inside the deadline. Losing that to
        // the clock would end a session on someone mid-word, so defer the whole
        // decision by one chunk quantum and ask again. Costs the window at most
        // one extra 256 ms in this boundary case, and only there.
        if !graceUsed, counters.consecutiveQualifyingChunks > 0 {
            Self.logVAD.info("No-speech deadline reached with a qualifying chunk pending corroboration; deferring one chunk")
            let timer = Timer(
                timeInterval: CarPlayVADQuantization.chunkDuration,
                repeats: false
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleSilenceTimeout(
                        generation: generation,
                        isFollowUp: isFollowUp,
                        graceUsed: true
                    )
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            // Same slot, same generation: corroboration during the grace still
            // invalidates this timer and bumps past its generation, so the
            // deferred decision is disarmed exactly like the original.
            initialSilenceTimer = timer
            return
        }

        let verdict = CapturePipelineHealth.classify(counters)
        logSilenceVerdict(verdict, counters: counters, isFollowUp: isFollowUp)

        guard verdict.isBroken else {
            // Healthy pipeline, nobody spoke. Say goodbye — on the cold-connect
            // window too. A modal that simply vanishes reads as a crash, and
            // "the app died" is the wrong thing for a driver to believe about
            // the thing they just started.
            // xcstrings
            endSession(speak: String(localized: "Talk to you later.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            return
        }
        // One spoken line for all three broken verdicts: a driver can act on
        // "the microphone isn't working" and cannot act on which layer of the
        // capture stack failed. The LOG above distinguishes them.
        // xcstrings: carplay-capture-health
        endSession(
            speak: String(
                localized: "carplay.error.captureBroken.speak",
                defaultValue: "Couldn't hear the car's microphone. Try again."
            , bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        )
    }

    /// Structured, fault-level record of a no-speech verdict, split across the
    /// two categories so a device log capture answers WHICH failure occurred:
    /// the capture-side counters under `CarPlayCapture`, the probability-side
    /// ones under `CarPlayVAD`. Device-audio facts only — no audio, no
    /// transcript, nothing user-authored.
    private func logSilenceVerdict(
        _ verdict: CapturePipelineVerdict,
        counters: CapturePipelineCounters,
        isFollowUp: Bool
    ) {
        let line = "verdict=\(verdict.rawValue) followUp=\(isFollowUp) "
            + "tapBuffers=\(counters.tapBuffersReceived) "
            + "convOK=\(counters.converterSuccesses) convFail=\(counters.converterFailures) "
            + "samples=\(counters.convertedSampleCount) peak=\(counters.peakAmplitude) "
            + "vadFrames=\(counters.vadFullFramesEnqueued) vadChunks=\(counters.vadChunksProcessed) "
            + "maxP=\(counters.maxProbability) nonFiniteP=\(counters.sawNonFiniteProbability) "
            + "vadTaskFailed=\(counters.vadTaskFailed)"

        if verdict.isBroken {
            Self.log.fault("CarPlay capture pipeline unhealthy at no-speech timeout: \(line, privacy: .public)")
        } else {
            Self.log.info("CarPlay no-speech timeout, pipeline healthy: \(line, privacy: .public)")
        }

        // Finite all-zero probabilities are NOT a broken verdict — a quiet cabin
        // looks exactly like this, and a quiet driver must never be told the
        // microphone failed. But it is also what a silently mis-compiled model
        // looks like, so it is worth a fault-level line of its own.
        if CapturePipelineHealth.hasSuspiciousAllZeroProbabilities(counters) {
            Self.logVAD.fault("Every VAD probability was zero across \(counters.vadChunksProcessed, privacy: .public) chunks; signing off as genuinely quiet")
        }
    }

    // MARK: - Capture tap (g4 / g5 / g8)

    /// `health` counters start a NEW EPOCH here. Every install — the first one
    /// and each reinstall after an engine reconfiguration — resets them, so a
    /// no-speech verdict describes the tap that is running now. Cumulative
    /// lifetime totals would let one healthy conversion from before a
    /// reconfiguration mask a pipeline that died right after it.
    private static func installCaptureTap(
        engine: AVAudioEngine,
        inputFormat: AVAudioFormat,
        fixedFormat: AVAudioFormat,
        captureFile: AVAudioFile,
        detector: EndOfSpeechDetector,
        health: CapturePipelineHealthCollector
    ) -> Bool {
        guard let converter = AVAudioConverter(from: inputFormat, to: fixedFormat) else {
            log.error("AVAudioConverter \(inputFormat.sampleRate, privacy: .public)Hz → 16 kHz failed")
            return false
        }

        var rawTapCount = 0
        health.beginTapEpoch()

        engine.inputNode.installTap(
            onBus: 0,
            bufferSize: 4096,
            format: inputFormat
        ) { [weak detector] buffer, _ in
            if rawTapCount < 5 {
                rawTapCount += 1
                log.info("RAW tap #\(rawTapCount, privacy: .public) frames=\(buffer.frameLength, privacy: .public) rate=\(buffer.format.sampleRate, privacy: .public)Hz \(buffer.format.channelCount, privacy: .public)ch")
            }
            health.recordTapBuffer()
            guard let converted = convertToFixedFormat(
                buffer,
                using: converter,
                outputFormat: fixedFormat
            ) else {
                health.recordConversionFailure()
                return
            }
            // Peak is measured on the CONVERTED samples, at the conversion, so
            // "real samples arrived and every one of them is digital zero" — a
            // hands-free microphone handed to us dead — is distinguishable from
            // "nothing converted at all". Scanning one buffer of floats is
            // cheap enough for the render thread, which already writes the same
            // buffer to disk on this callback.
            health.recordConversion(
                sampleCount: Int(converted.frameLength),
                peak: peakAmplitude(of: converted)
            )
            try? captureFile.write(from: converted)
            detector?.processFixedBuffer(converted)
        }
        return true
    }

    /// Largest absolute sample amplitude in a mono Float32 buffer. Returns 0 for
    /// a buffer with no channel data — the caller only reaches this after a
    /// successful conversion into the fixed format, so that is a no-samples
    /// reading rather than a silent one.
    private nonisolated static func peakAmplitude(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0] else { return 0 }
        var peak: Float = 0
        for index in 0..<Int(buffer.frameLength) {
            let magnitude = abs(channel[index])
            if magnitude.isFinite, magnitude > peak { peak = magnitude }
        }
        return peak
    }

    /// g5. Resample to the fixed format. `.noDataNow` (NOT `.endOfStream`).
    private nonisolated static func convertToFixedFormat(
        _ input: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        outputFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let inputSampleRate = input.format.sampleRate
        guard inputSampleRate > 0 else { return nil }

        let outputCapacity = AVAudioFrameCount(
            ceil(Double(input.frameLength) * outputFormat.sampleRate / inputSampleRate)
        )
        guard outputCapacity > 0,
              let output = AVAudioPCMBuffer(
                  pcmFormat: outputFormat,
                  frameCapacity: outputCapacity
              ) else { return nil }

        var error: NSError?
        var supplied = false
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return input
        }

        guard status != .error, error == nil, output.frameLength > 0 else {
            return nil
        }
        return output
    }

    /// g8. React to an `AVAudioEngineConfigurationChange` mid-recording.
    @MainActor
    private func handleEngineConfigurationChange() {
        guard state == .recording,
              let engine = captureEngine,
              let captureFile = self.captureFile,
              let detector = endOfSpeechDetector else {
            return
        }

        let newFormat = engine.inputNode.outputFormat(forBus: 0)
        Self.log.info("Engine reconfig: new input \(newFormat.sampleRate, privacy: .public)Hz \(newFormat.channelCount, privacy: .public)ch")

        guard newFormat.sampleRate > 0, newFormat.channelCount > 0 else {
            Self.log.error("Reconfig delivered degenerate format; ending turn")
            Task { await self.endRecordingForUpload() }
            return
        }

        engine.inputNode.removeTap(onBus: 0)

        guard Self.installCaptureTap(
            engine: engine,
            inputFormat: newFormat,
            fixedFormat: Self.captureFixedFormat,
            captureFile: captureFile,
            detector: detector,
            // New tap, new epoch — see `installCaptureTap`.
            health: healthCollector
        ) else {
            Self.log.error("Tap reinstall failed after reconfig; ending turn")
            Task { await self.endRecordingForUpload() }
            return
        }

        if !engine.isRunning {
            do {
                try engine.start()
                Self.log.info("Engine restarted after reconfig")
            } catch {
                // Reduced to the NSError domain/code — never
                // `localizedDescription`. This file also does STT networking, so
                // an error text logged here can carry the user's gateway or
                // custom-endpoint hostname into the unified log (and from there
                // into any sysdiagnose attached to a public issue). Domain + code
                // are numbers/constants and cannot. Same reduction the two share
                // extensions use; it is what lets this file leave
                // `LoggingPrivacyDriftGuardTests.errorTextVettedFileNames`.
                let nsError = error as NSError
                Self.log.error("Engine restart failed after reconfig: \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public)")
                Task { await self.endRecordingForUpload() }
            }
        }
    }

    /// Stop the capture engine, remove the tap, release the file. Idempotent.
    /// Does NOT deactivate the audio session — that is session-scoped.
    private func tearDownCapture() {
        engineConfigChangeObserver = nil
        if let engine = captureEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        captureEngine = nil
        captureFile = nil
        endOfSpeechDetector?.stop()
        endOfSpeechDetector = nil
    }

    /// g13. Per-recording hard cap (`Constants.maxAudioDuration`, 300s).
    /// Single-slot, `.common` run-loop mode — same arrangement as the no-speech
    /// timer above.
    private func scheduleMaxDurationTimer() {
        recordingMaxDurationTimer?.invalidate()
        let timer = Timer(
            timeInterval: Constants.maxAudioDuration,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .recording else { return }
                await self.endRecordingForUpload()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingMaxDurationTimer = timer
    }

    private func endRecordingForUpload() async {
        guard state == .recording else { return }
        await processRecording()
    }

    // MARK: - STT hop (foreground) + converse dispatch

    /// Compress → STT (foreground, short background-task wrap) → on success
    /// append the user turn + stamp the pointer + assemble priors + start the
    /// converse hop. Stays in `.processing` ("Thinking…") while the
    /// converse hop runs; the converse delegate routes the reply back to
    /// `handleBackgroundReply(...)` (foreground + matching) or persist-only.
    private func processRecording() async {
        // The listen this upload belongs to. Every hop below that resumes after
        // an `await` compares against it before touching session state — see
        // `listenAttemptID` for why the turn token cannot do this job.
        let attemptID = listenAttemptID

        // Frozen for this recording. `sessionDestination` is session state and
        // everything below suspends, so reading it a second time after an
        // `await` could hand this recording to the other lane's ending.
        let destination = sessionDestination

        guard let url = recordingURL else {
            // xcstrings
            endSession(speak: String(localized: "Couldn't save — try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            return
        }

        invalidateTimers()
        tearDownCapture()

        let audioData: Data
        do {
            audioData = try Data(contentsOf: url)
            // Chat's bytes are in memory and nothing will ever want the
            // container file again, so it goes now, exactly as it always has.
            // The Work lane KEEPS it until the compressed bytes are parked in
            // the retry queue: this is the one lane that promises the recording
            // survives, and a promise made while the only copy is a `Data` in a
            // process the OS can kill is not one. `endSession` removes it on
            // every terminal path, so no path can leak it.
            if destination == .chat {
                try? FileManager.default.removeItem(at: url)
            }
        } catch {
            // xcstrings
            endSession(speak: String(localized: "Couldn't save — try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            return
        }

        state = .processing
        voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.processing)
        beginBackgroundTask()

        let compression = await AudioCompressor.compress(audioData)

        // The compression suspends, and BOTH lanes below it end sessions — the
        // chat lane through `endRefusalBelowFork`'s chat arm and
        // `endSession(speak:)`, the Work lane through `secureWorkNote`. Asking
        // this only on the Work branch left the chat branch free to raise a
        // refusal for a listen the driver had already abandoned, and
        // `endSession` ends whatever session is live — so an earlier chat's
        // "Add your STT key" could end the Work note started in its place and
        // delete its partial recording.
        guard isCurrentListen(attemptID) else {
            endBackgroundTask()
            return
        }

        // THE WORK FORK. Everything below this point is shared — the key
        // verdict, the speech hop, the transcript — and every one of those
        // steps can refuse. On the Work lane the recording is therefore PARKED
        // first, so a refusal below leaves a capture the phone can finish
        // rather than nothing at all. The desk stays empty until the words
        // arrive. Nothing on this branch touches a gateway ref or a
        // conversation.
        var workCapture: WorkNoteCapture?
        if destination == .work {
            guard let secured = await secureWorkNote(
                compression: compression,
                containerURL: url,
                attemptID: attemptID
            ) else {
                endBackgroundTask()
                return
            }
            workCapture = secured
        }

        // AUDIO CLEANUP MANDATE, caller's half. The scratch copy the Work lane
        // wrote above lives until the speech hop takes it — `transcribe`
        // deletes it on every one of its own exits — so the only paths that
        // could leak it are the refusals BETWEEN the fork and that call (the
        // custom-endpoint refusal, the key verdicts, the staleness check).
        // Handing it over is the flag; anything else deletes it.
        var workUploadHandedToSTT = false
        defer {
            if let workCapture, !workUploadHandedToSTT {
                try? FileManager.default.removeItem(at: workCapture.audioFileURL)
            }
        }

        // A reservation lasts one deferred-notification window and the speech
        // hop below can outlast it, so a live holder has to keep asking for it.
        // Renewal can itself fail (a store the OS suspended, a write refused),
        // so the hold is never ASSUMED downstream: `publishWorkNoteTranscript`
        // re-asks `stillOwnsCapture` before it writes, because a lapsed hold
        // can be taken by the phone's retry card — which transcribes the same
        // bytes and publishes its own words under this same id — and this lane
        // would then race that surface for the card.
        let workLeaseRenewal: Task<Void, Never>?
        if let workCapture {
            let token = workCapture.guardToken
            workLeaseRenewal = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(
                        nanoseconds: UInt64(PendingRetryGuard.leaseRenewalInterval * 1_000_000_000)
                    )
                    guard !Task.isCancelled else { return }
                    await PendingRetryGuard.renew(token)
                }
            }
        } else {
            workLeaseRenewal = nil
        }
        defer { workLeaseRenewal?.cancel() }

        let cachedKey = CarPlaySettings.shared.sttAPIKey
        let cachedLanguage = CarPlaySettings.shared.preferredLanguage
        // Per-preset custom model override (Feature 1). Cached atomically in
        // `CarPlaySettings.refreshFromSettings()` so it pairs with the active
        // preset; threaded into `transcribe(customModel:)` below so a Gemini /
        // Qwen override applies on the in-car surface too. The BYO custom
        // endpoint (`customConfig`) is not cached for CarPlay at V1.
        let cachedCustomModel = CarPlaySettings.shared.customModel
        // Bound ONCE, then reused for both the provider lookup and the key
        // re-read below, so the live Keychain read can only ever name the preset
        // this turn resolved.
        let cachedPresetID = CarPlaySettings.shared.activePresetID
        let provider = STTProvider.lookup(id: cachedPresetID)

        // BYO custom endpoint — excluded on CarPlay at V1 (no `customConfig`
        // is cached here, so the transcribe would throw
        // `sttCustomEndpointNotConfigured` anyway). Speak the ACCURATE copy
        // up front: with `.none` keyless auth there is no key to add, so the
        // missing-key prompt below would be misleading.
        if provider.dynamicEndpointKey != nil {
            // xcstrings: hardening
            endRefusalBelowFork(
                workCapture,
                chatLine: String(localized: "Custom voice endpoints aren't available in the car. Pick another provider in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
            return
        }

        // The key question through `STTKeyReadiness`, the same helper every other
        // refusal lane uses — in-process providers (Apple on-device, authorised
        // by TCC) need no key at all and that arm lives inside its `requiresKey`,
        // so this is one call and not two branches. `customConfig` is nil because
        // a dynamic-endpoint preset returned above; for every preset that reaches
        // here `requiresKey` ignores it.
        //
        // RE-RESOLVED at capture time, not read off the cache. `CarPlaySettings`
        // lives for the whole process and refreshes only at launch and on a
        // settings change, so a launch that happened before first unlock caches a
        // nil that no unlock ever clears — and the driver would hear "add your
        // STT key" for every capture of the drive, with the key sitting correctly
        // on the phone in their pocket. `resolve` short-circuits on a usable
        // cached key, so the happy path still never enters the Keychain from
        // CarPlay scene context (the stall this cache exists to avoid); only the
        // path that is about to refuse pays for a live read.
        let readiness = await STTKeyReadiness.resolve(
            presetID: cachedPresetID,
            snapshotKey: cachedKey,
            provider: provider,
            customConfig: nil
        )
        // The key question suspends, and EVERY verdict below it either speaks
        // or writes to the desk — on both lanes. A session that ended under
        // this hop must reach neither.
        //
        // NOT scoped to `workCapture`. `endRefusalBelowFork` takes its chat arm
        // whenever `workCapture` is nil, and that arm is `endSession(speak:)`,
        // which ends WHATEVER session is live — so an earlier chat resuming
        // here with `.notConfigured` would speak "Add your STT key" over the
        // Work note the driver started in its place and delete its partial
        // recording. The `workUploadHandedToSTT` defer above still removes the
        // Work lane's scratch copy on this exit.
        guard isCurrentListen(attemptID) else {
            endBackgroundTask()
            return
        }
        let apiKey: String
        switch readiness {
        case .ready(let key):
            apiKey = key
        case .notConfigured:
            // PROVABLE absence — the only reading this sentence is true of.
            // xcstrings
            endRefusalBelowFork(
                workCapture,
                chatLine: String(localized: "Add your STT key in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
            return
        case .unreadable:
            // The Keychain could not answer. Never "add your key": the driver
            // may well have one, and telling them to go and add it while they
            // are driving is both false and useless. Says what to do instead,
            // and names the device — CarPlay runs on the iPhone, so the phone in
            // the dock or the pocket is what has to be unlocked.
            //
            // The unlock is HEDGED, exactly as code 75's shared copy hedges it,
            // because a locked Keychain is only the common reading of
            // `.unreadable`: `APIKeyReadResult.classify` also lands an auth
            // failure, an IPC error and an `errSecDecode` payload here. An
            // unconditional "unlock your iPhone" would send a driver whose phone
            // is already unlocked to do the one thing that cannot help, once per
            // capture, for the rest of the drive. Kept to one short conditional
            // because this line is HEARD — a driver cannot re-read it.
            //
            // On the CHAT lane the capture itself is lost: that lane preserves
            // nothing, so "try again" means speak again, which is exactly what
            // the driver can do once the phone is unlocked. The WORK lane tried
            // to park its bytes above the fork, and whether that succeeded
            // decides which sentence is true — `endRefusalBelowFork` hands the
            // question to `endWorkNote` rather than guessing at it here.
            // xcstrings
            endRefusalBelowFork(
                workCapture,
                chatLine: String(localized: "Couldn't read your STT key. If your iPhone just restarted, unlock it and try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
            return
        }

        // The Work lane wrote its copy above the fork — the retry record names
        // that file — so it hands the same URL to the speech hop rather than
        // writing a second one beside it.
        let uploadURL: URL
        if let workCapture {
            uploadURL = workCapture.audioFileURL
            // Every refusal that could have leaked it is behind us, and the
            // next statement that touches this URL is `transcribe`, which owns
            // the file's deletion from here.
            workUploadHandedToSTT = true
        } else {
            let chatUploadURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("carplay_upload_\(UUID().uuidString).m4a")
            do {
                try compression.data.write(to: chatUploadURL, options: .atomic)
            } catch {
                // xcstrings
                endSession(speak: String(localized: "Couldn't save — try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                return
            }
            uploadURL = chatUploadURL
        }

        do {
            let response = try await STTClient.shared.transcribe(
                audioFileURL: uploadURL,
                apiKey: apiKey,
                language: cachedLanguage,
                provider: provider,
                customModel: cachedCustomModel
            )
            // Privacy invariant: never log the transcript text.
            Self.log.info("STT success: \(response.text.count, privacy: .public) chars")

            // STT landed. The uploader owns any further execution allowance.
            endBackgroundTask()

            // (a) Before acting on the STT result at all. A slow response can
            // land after End and a fresh session, and every branch below either
            // ends a session or re-arms one — on the wrong session, that is a
            // conversation killed by a request the driver already abandoned.
            guard isCurrentListen(attemptID) else {
                Self.log.info("Stale STT success; dropping")
                return
            }

            let transcript = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else {
                if let workCapture {
                    // A Work note is ONE recording, not a conversation, so
                    // there is nothing to retry the driver into: whatever
                    // survived is already where it can be finished from.
                    // `handleEmptyTurn`'s re-arm belongs to the chat lane and
                    // would hold the car's radio for a second listening window
                    // over a note this lane cannot improve.
                    endWorkNote(workCapture, wordsOnDesk: false)
                    return
                }
                // The user DID speak (VAD endpointed corroborated audio) but STT
                // returned nothing. Retry once before giving up — see
                // `handleEmptyTurn`.
                handleEmptyTurn(attemptID: attemptID)
                return
            }

            consecutiveEmptyTurns = 0
            if let workCapture {
                await publishWorkNoteTranscript(workCapture, transcript: transcript, attemptID: attemptID)
                return
            }
            await startConverseHop(transcript: transcript, attemptID: attemptID)

        } catch let error as AppError {
            // NO ref on purpose, both arms: only the STT hop throws into here
            // (`startConverseHop` above owns its own catch and never rethrows),
            // so the machine that failed is the speech provider and no gateway
            // capability is in play. `nil` → `.neutral`, today's wording.
            endBackgroundTask()
            guard isCurrentListen(attemptID) else { return }
            if let workCapture {
                // EVERY speech verdict lands the same way on this lane, which
                // is why it is decided here rather than case by case: none of
                // them can reach the desk, so the only question left is what
                // survived — and `endWorkNote` is the one place that answers
                // it. `speakErrorAndEnd` is deliberately not reached: its copy
                // describes a failed ASK, and nothing was asked.
                endWorkNote(workCapture, wordsOnDesk: false)
                return
            }
            // The provider's own "there was no speech in that" verdict means
            // exactly what an empty transcript means, so it takes the same
            // retry-once path rather than killing the session on the first one.
            if case .noSpeechDetected = error {
                handleEmptyTurn(attemptID: attemptID)
                return
            }
            speakErrorAndEnd(error)
        } catch {
            endBackgroundTask()
            guard isCurrentListen(attemptID) else { return }
            if let workCapture {
                endWorkNote(workCapture, wordsOnDesk: false)
                return
            }
            speakErrorAndEnd(.unknown(error))
        }
    }

    // MARK: - Work lane (one-shot; never reaches a gateway)

    /// A Work note past the fork, and what the rest of the lane needs to finish
    /// it.
    ///
    /// Its existence means only that the lane is still going. Whether anything
    /// is PARKED is a separate question, answered by `guardToken.isDurable`,
    /// and the two have to stay separate because a refused park does not end
    /// the note: recognition still runs, and a words card written afterwards is
    /// durable whether or not the recording behind it ever reached the queue.
    /// What the park decides is what may be destroyed and what may be said —
    /// see `unparkedContainerURL` and `endWorkNote`.
    struct WorkNoteCapture: Sendable {
        /// Names the desk card the words will become AND the queue entry, so a
        /// retry an app launch later publishes that same card instead of a
        /// second one beside it.
        let captureID: UUID
        /// When the driver spoke. Carried rather than re-minted at the desk
        /// write, so the card is dated by the note and not by however long the
        /// speech hop took.
        let createdAt: Date
        /// The compressed copy the speech hop reads. Written before the queue
        /// entry so the entry's metadata can name it.
        let audioFileURL: URL
        /// The reservation this process holds over the queue entry it armed —
        /// or a token holding none, when the store refused the park.
        let guardToken: PendingRetryGuard.Token
        /// The raw container file, carried ONLY while it is the last copy of
        /// the recording — that is, only when the park was refused. Nil once
        /// the queue holds its own copy, because phase one deleted it then.
        /// Whoever makes the words durable deletes it.
        let unparkedContainerURL: URL?
    }

    /// What the driver is told about a Work note that survived.
    ///
    /// A closed set of TWO, because the words are the artifact and there are
    /// only two ways a note can survive: the words are on the desk, or the
    /// recording is waiting on the phone for them. "The recording is on the
    /// desk" is not a state this lane can produce at all, and a note that
    /// survived NEITHER way is not an outcome of this enum — see
    /// `workNoteOutcome`, which answers nil there. The sentence is HEARD once
    /// at speed by somebody who cannot re-read it, so each case has to be true
    /// of exactly the state it names.
    enum WorkNoteOutcome: Sendable, Equatable {
        /// The words are on the desk. Nothing is outstanding.
        case saved
        /// The desk holds nothing and the bytes are parked in the phone's retry
        /// queue. Every refusal below the fork over a PARKED capture lands
        /// here, and so does a transcript that came back empty — the driver's
        /// next step is the same in all of them.
        case keptOnPhone
    }

    /// The outcome as a pure function of the two facts that decide it, or nil
    /// when the note has no outcome to report at all.
    ///
    /// THE DESK IS THE OUTER QUESTION and the park the inner one, because the
    /// words are the artifact: a note whose words are on the desk is saved
    /// whether or not the recording that carried them was ever parked, and the
    /// best-effort path through a refused park reaches exactly that pair.
    ///
    /// NIL is the fourth cell — nothing parked and nothing on the desk — and it
    /// is deliberately not a case of the enum. It is not a state of the note;
    /// it is the ordinary "nothing survived" failure any capture can have, and
    /// it takes the same raw line the lane speaks above the fork. `.keptOnPhone`
    /// there would send a driver to a queue that holds nothing.
    ///
    /// Extracted so the whole mapping is testable without a CarPlay scene.
    nonisolated static func workNoteOutcome(
        recordingParked: Bool,
        wordsOnDesk: Bool
    ) -> WorkNoteOutcome? {
        if wordsOnDesk { return .saved }
        return recordingParked ? .keptOnPhone : nil
    }

    /// The spoken line for an outcome. Two distinct sentences, and the
    /// distinctness is load-bearing: a driver who hears the same acknowledgement
    /// whether or not their words landed has no way to know they need to open
    /// the phone.
    nonisolated static func workNoteAcknowledgement(for outcome: WorkNoteOutcome) -> String {
        switch outcome {
        case .saved:
            // xcstrings
            return String(localized: "carplay.work.saved.speak", defaultValue: "Saved to Work.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .keptOnPhone:
            // Names the DEVICE and the ACTION, because those are the only two
            // things a driver can act on later, and claims nothing about the
            // desk — which holds nothing at all in this state.
            // xcstrings
            return String(
                localized: "carplay.work.keptOnPhone.speak",
                defaultValue: "Kept on your iPhone. Open Conduck to add it to Work."
            , bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }

    /// End a Work note on the one sentence that is true of it.
    ///
    /// THE SINGLE EXIT for the Work lane, so the three sentences are decided in
    /// one place from the two facts that decide them rather than at each of the
    /// six sites that end a note. `wordsOnDesk` is the caller's own observation
    /// — only the site that ran the desk write knows it — and the park is read
    /// off the token, because no site can tell from its own position whether
    /// the arm took a claim.
    private func endWorkNote(_ capture: WorkNoteCapture, wordsOnDesk: Bool) {
        guard let outcome = Self.workNoteOutcome(
            recordingParked: capture.guardToken.isDurable,
            wordsOnDesk: wordsOnDesk
        ) else {
            // Nothing is parked and nothing is on the desk, so the honest line
            // is the one that claims neither.
            // xcstrings
            endSession(speak: String(localized: "Couldn't save — try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            return
        }
        endSession(speak: Self.workNoteAcknowledgement(for: outcome))
    }

    /// End a capture refused AFTER the Work fork.
    ///
    /// The two lanes disagree about what a refusal there costs, and the whole
    /// point of the fork is that they do: Chat kept nothing, so its own line
    /// stands; Work has a note to account for, and only `endWorkNote` knows
    /// which of its three sentences is true of this one.
    private func endRefusalBelowFork(_ workCapture: WorkNoteCapture?, chatLine: String) {
        guard let workCapture else {
            endSession(speak: chatLine)
            return
        }
        endWorkNote(workCapture, wordsOnDesk: false)
    }

    /// PHASE 1 — park the recording where it survives this process, before a
    /// single word has been transcribed. NOTHING IS WRITTEN TO THE DESK HERE.
    ///
    /// The ORDER is the feature, and it is the same order every other Work
    /// voice lane runs: the bytes reach `PendingRetryStore` — device-local,
    /// never synced — so a process the OS kills mid-drive leaves a retryable
    /// capture rather than nothing. The desk waits for the words, because the
    /// words are the artifact and a recording on the desk is a copy of the
    /// audio riding the person's private CloudKit for ever.
    ///
    /// The entry is stamped `.phaseOneFailed`, which is the ORDINARY state of
    /// every fresh Work capture and not an error: it says the desk holds
    /// nothing, so these bytes are the only copy. `sourceDevice` is written on
    /// the entry too, because the surface the words were SPOKEN at is a fact
    /// only this process knows and the card that is eventually published — here
    /// or from the phone's retry, an app launch later — has to carry it either
    /// way.
    ///
    /// Returns nil when the lane is over — the session moved on under a
    /// suspension, or the capture could not be parked and the driver has
    /// already been told. A non-nil answer is the fork's promise that the bytes
    /// are parked under a reservation this process holds.
    private func secureWorkNote(
        compression: CompressionResult,
        containerURL: URL,
        attemptID: UInt64
    ) async -> WorkNoteCapture? {
        let captureID = UUID()
        let createdAt = Date()
        // `carplay_` prefix on purpose: the launch sweep in
        // `AgentDownloadScratch` owns that namespace, so a file left behind by
        // a process that died mid-capture is still collected.
        let audioFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("carplay_work_\(captureID.uuidString).\(compression.format.fileExtension)")
        do {
            try compression.data.write(to: audioFileURL, options: .atomic)
        } catch {
            // Nothing is preserved and nothing is on the desk, so the honest
            // line is the one that claims neither.
            // xcstrings
            endSession(speak: String(localized: "Couldn't save — try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            return nil
        }

        // AUDIO CLEANUP MANDATE. From here the scratch file has exactly one
        // owner: this function until it hands the capture back, `STTClient`'s
        // own `defer` once the caller passes it to `transcribe`, and the
        // caller's `defer` for the refusals in between. Deleting it costs
        // nothing the retry lane needs — `PendingRetryGuard.arm` writes its own
        // App Group copy of the same bytes, and the in-app retry
        // re-materialises a fresh temp file from THOSE (the metadata's
        // `audioFileURL` is bookkeeping, never read back). On the one exit
        // where that copy does NOT exist — a park the store refused — the
        // container file is what is kept instead, so no exit here destroys the
        // last copy of the recording.
        var handedOff = false
        defer {
            if !handedOff { try? FileManager.default.removeItem(at: audioFileURL) }
        }

        let token = await PendingRetryGuard.arm(
            audio: compression.data,
            metadata: PendingRetryMetadata(
                id: captureID,
                createdAt: createdAt,
                audioFileURL: audioFileURL,
                preferredLanguage: CarPlaySettings.shared.preferredLanguage,
                attemptCount: 1,
                lastErrorCode: nil,
                destination: .work,
                // The desk holds nothing yet, which is what every fresh Work
                // capture looks like. Written at the arm rather than left nil,
                // because a recovery an app launch later reads this field to
                // decide whether an id naming no card is a publication that
                // never happened or a card the person deleted.
                publicationState: .phaseOneFailed,
                // The surface the words were SPOKEN at, which no later process
                // can derive: this process is an iPhone, and the note was
                // dictated at the wheel. Carried on the entry so the card comes
                // out the same whether it is published here or from the phone.
                sourceDevice: "carplay"
            ),
            // A driver is never asked for notification permission: CarPlay has
            // nowhere to show the prompt, and the road is not the place to
            // answer one. An authorisation the person already granted still
            // carries the recovery notice.
            requestNotificationAuthorization: false
        )

        // A PARK THAT WAS NOT CONFIRMED IS NOT A PARK. `arm` answers with a
        // token whether or not the save landed and whether or not the
        // reservation was granted, so `isDurable` — bytes on disk AND a
        // reservation this process holds — is the only reading that licenses
        // destroying a copy or promising the driver one.
        //
        // It does NOT end the lane. The words are the artifact, and a words
        // card written after a refused park is durable in its own right, so
        // recognition still runs BEST EFFORT: the driver's note reaching the
        // desk is strictly better than a refusal that costs them the whole
        // thing. Only two things change, and both are carried on the capture —
        // the container file is kept as the last copy of the recording, and no
        // line below may say the note is waiting on the phone.
        let parked = token.isDurable
        if parked {
            // Only now is the container file expendable — the queue holds its
            // own copy of the compressed bytes and the temp file above holds
            // the copy the speech hop reads, so this is the first instant at
            // which deleting it loses nothing. (`endSession` removes it again
            // on every terminal path; a second removal is a no-op.)
            try? FileManager.default.removeItem(at: containerURL)
        } else {
            // FACT only. Ships in Release: a park that fails at the wheel is
            // precisely what a DEBUG-only print never shows.
            Self.log.error("CarPlay Work capture not parked")
        }

        guard isCurrentListen(attemptID) else { return nil }
        // The scratch file leaves with the capture: the caller reads it for the
        // speech hop and owns it from here.
        handedOff = true
        return WorkNoteCapture(
            captureID: captureID,
            createdAt: createdAt,
            audioFileURL: audioFileURL,
            guardToken: token,
            unparkedContainerURL: parked ? nil : containerURL
        )
    }

    /// PHASE 2 — the words become the card, and whatever the recording was
    /// costing is released only once they have.
    ///
    /// This is the ONLY desk write on the lane. `publishTranscript` is
    /// idempotent by id: a capture whose card already stands answers with it
    /// rather than writing a second one, which is what makes a replay after a
    /// lost session harmless. A THROW means nothing was written — the entry
    /// stays armed with its bytes and its words, and the phone's retry card
    /// finishes it.
    ///
    /// The durable act happens before the spoken one, and the staleness check
    /// sits BETWEEN them on purpose: a session that ended under the write still
    /// owns a finished capture, and leaving it queued would put a retry card on
    /// the phone for words that are already on the desk.
    ///
    /// THE WORDS ARE PARKED ON THE QUEUE ENTRY FIRST, before anything is asked
    /// about them. The desk write can throw after recognition already
    /// succeeded — and without the parking the transcript would exist only in
    /// this process, so the phone's retry would have to buy the same words a
    /// second time. Parking BEFORE the write also covers a kill during it. The
    /// stamp stays `.phaseOneFailed` there because it is still true: the desk
    /// holds nothing until the line below returns. Its result is CHECKED and
    /// non-fatal — a park that did not land costs one more recognition on a
    /// later retry, which is not a reason to withhold a card the driver can
    /// have right now.
    ///
    /// OWNERSHIP is asked wherever there is a reservation to ask about, and
    /// before the write. Lease renewal is best-effort and the speech hop can
    /// outlast the window, so a lapsed hold can be taken by the phone's retry
    /// card, which transcribes the same bytes and publishes its own words under
    /// this same id; writing here afterwards would race that surface for the
    /// card. It is SKIPPED when the arm took no claim, because
    /// `stillOwnsCapture` answers false for a claimless token and on this lane
    /// that state is not "somebody else has it" — it is the refused park the
    /// best-effort path exists to rescue, and refusing there would throw away
    /// the driver's words to protect an entry nobody holds.
    ///
    /// WHAT THE SUCCESS PATH RELEASES depends on what phase one managed to
    /// keep: a parked capture is stamped `.published` and disarmed (which is
    /// what deletes the parked audio), while a refused park has no entry to
    /// stamp or clear and instead hands back the raw container file it had been
    /// holding — the words card is the durable copy now, so the recording it
    /// came from has nothing left to protect.
    private func publishWorkNoteTranscript(
        _ capture: WorkNoteCapture,
        transcript: String,
        attemptID: UInt64
    ) async {
        let wordsParked = await PendingRetryGuard.recordPublicationState(capture.guardToken, transcript: transcript, publicationState: .phaseOneFailed)
        guard isCurrentListen(attemptID) else { return }
        if !wordsParked {
            // FACT only — no transcript, no id. Not a refusal: the words are in
            // memory and the desk write below is what the driver is waiting
            // for. What it costs is one more recognition if this process dies
            // in the next few lines.
            Self.log.error("CarPlay Work words not parked")
        }
        if capture.guardToken.isDurable {
            guard await PendingRetryGuard.stillOwnsCapture(capture.guardToken) else {
                // Nothing is written and nothing is disarmed — the entry
                // belongs to whichever surface holds it, and that surface's
                // verdict is the one that counts.
                Self.log.info("CarPlay Work capture overtaken; words not published")
                guard isCurrentListen(attemptID) else { return }
                endWorkNote(capture, wordsOnDesk: false)
                return
            }
            // The ownership question suspends, and everything below it either
            // speaks or writes.
            guard isCurrentListen(attemptID) else { return }
        }

        voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.saving)
        do {
            _ = try await WorkVoiceCaptureCoordinator.publishTranscript(
                transcript,
                forCapture: capture.captureID,
                createdAt: capture.createdAt,
                sourceDevice: "carplay",
                // NO PICTURE AT THE WHEEL. A car note is spoken words and
                // nothing else, so this card is never a companion to a
                // screenshot; stated rather than defaulted so the day a picture
                // reaches this lane it has to be a deliberate edit.
                attachedTo: nil
            )
        } catch {
            // FACT only (no transcript, no id) — see the phase-one line.
            Self.log.error("CarPlay Work words not published")
            guard isCurrentListen(attemptID) else { return }
            endWorkNote(capture, wordsOnDesk: false)
            return
        }

        if capture.guardToken.isDurable {
            // The verdict before the release, in that order: a clear that fails
            // leaves an entry a recovery can read, and `.published` is what
            // tells that recovery the card it cannot find was published and
            // then deleted by the person, rather than never written at all.
            await PendingRetryGuard.recordPublicationState(capture.guardToken, publicationState: .published)
            await PendingRetryGuard.disarm(capture.guardToken)
        } else if let containerURL = capture.unparkedContainerURL {
            // No entry exists to stamp or clear. What phase one kept instead is
            // this file, and the card that just landed is what makes it
            // expendable.
            try? FileManager.default.removeItem(at: containerURL)
        }
        guard isCurrentListen(attemptID) else { return }
        endWorkNote(capture, wordsOnDesk: true)
    }

    /// Whether `attemptID` still names the live listen of a live session.
    private func isCurrentListen(_ attemptID: UInt64) -> Bool {
        sessionActive && listenAttemptID == attemptID
    }

    /// A startup that resumed into a session it no longer owns has just
    /// finished disposing of its half-built capture. Hand the arming slot on.
    ///
    /// `isArmingListen` is a PROCESS latch, not a session one, and it is the
    /// one piece of state a superseded startup holds that its replacement
    /// needs. The sequence is End → `beginWorkNote` → `startListening`, and
    /// that third call is refused at the latch because this startup is still
    /// suspended; nothing re-arms afterwards, so the driver gets a session with
    /// End on the screen and a microphone that was never started. Deferred into
    /// a `Task` because the `defer` that clears the latch has not run yet.
    ///
    /// Cannot spin: the re-arm is refused unless a session is live and idle,
    /// and every generation bump comes from a real session or listen change.
    private func handOnArmingSlotAfterAbandonedStartup() {
        guard sessionActive, state == .idle else { return }
        Self.log.info("CarPlay startup superseded — re-arming for the session that replaced it")
        Task { await startListening(isFollowUp: false) }
    }

    // MARK: - Empty-turn retry

    /// A turn produced nothing usable — an empty transcript, or the provider's
    /// `noSpeechDetected`. Retry once, then sign off.
    ///
    /// Never mints or mutates the converse turn token: no turn happened, and a
    /// token spent on silence would name a turn no reply can ever match.
    private func handleEmptyTurn(attemptID: UInt64) {
        let outcome = CarPlayEmptyTurnPolicy.outcome(after: consecutiveEmptyTurns)
        consecutiveEmptyTurns = CarPlayEmptyTurnPolicy.nextCount(after: consecutiveEmptyTurns)
        // xcstrings
        let prompt = String(localized: "Didn't catch that — try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)

        switch outcome {
        case .retryListening:
            Self.log.info("Empty turn \(self.consecutiveEmptyTurns, privacy: .public); prompting and re-arming")
            speakThenRearm(prompt, expectedListenID: attemptID)
        case .endSession:
            Self.log.info("Empty turn \(self.consecutiveEmptyTurns, privacy: .public); signing off")
            endSession(speak: prompt)
        }
    }

    /// Speak a fixed prompt and, on completion, re-arm the microphone for
    /// another listen. The ONE path a retry takes.
    ///
    /// Everything is re-validated in the completion rather than assumed, for a
    /// specific reason: `CarPlaySpeechService.speak` fires its completion after
    /// a CANCELLATION as well as after a finish, and every session teardown
    /// cancels in-flight speech. So a completion running here does not mean the
    /// prompt was heard, or even that the session still exists.
    private func speakThenRearm(_ phrase: String, expectedListenID: UInt64) {
        // (b) Before starting the retry prompt.
        guard isCurrentListen(expectedListenID) else { return }
        guard isSceneActive else {
            // Backgrounded: the unsolicited-audio guard forbids speaking, and a
            // backgrounded session ends silently.
            endSession(speak: nil)
            return
        }

        state = .speaking
        voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.speaking)
        CarPlaySpeechService.shared.speak(phrase) { [weak self] in
            guard let self else { return }
            // (c) In the prompt's TTS completion.
            guard self.isCurrentListen(expectedListenID) else { return }
            guard self.isSceneActive else {
                self.endSession(speak: nil)
                return
            }
            if self.isMicMuted {
                // Muted during the prompt: park passive on `.muted` exactly as
                // the reply path does. `unmute()` re-arms from there, and only
                // from there — which is what keeps this from becoming a second
                // listener.
                self.state = .muted
                self.voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.muted)
                return
            }
            Task { await self.reArmAfterSettle(expectedListenID: expectedListenID) }
        }
    }

    /// Resolve-or-create the session's conversation, append the user turn,
    /// assemble client-owned priors, mint a fresh turn token, and start the
    /// converse hop. Stays in `.processing`.
    ///
    /// `isCurrentListen(attemptID)` after EVERY suspension, the same contract
    /// the capture→STT path keeps and for a sharper reason: `currentTurnToken`
    /// is still `0` for this turn until the mint below, so an End or a
    /// backgrounding landing anywhere above it cancels NOTHING — `endSession`
    /// finds the sentinel and the resumed hop would go on to mint a fresh token
    /// and dispatch a transcript the driver already abandoned. The guards are
    /// what stop that, and they also keep a hop whose session has been replaced
    /// (a Work note started meanwhile) from overwriting the live session's
    /// fields or ending it through the error arm. Below the mint the token is
    /// non-zero, so cancellation covers the rest.
    /// Settle a user turn this hop appended and then abandoned above the
    /// uploader.
    ///
    /// `status: "sending"` has exactly ONE writer — `CarPlayConverseUploader`'s
    /// delegate — so a hop that returns or throws before `uploadConverse`
    /// creates no task and nothing ever flips the row. The phone then shows an
    /// unresolved send with no Retry until the next launch's sweep, which is a
    /// repair, not a settlement. `failed` is the honest terminal (there is no
    /// `cancelled` send state) and it is what puts the Retry chip in the thread
    /// — the same value the uploader's own pre-dispatch cancel arm writes.
    ///
    /// Addressed BY MESSAGE ID, and the store touches only a `user` row still
    /// reading `sending`: it cannot reach a replacement session's fields, a
    /// sibling in-flight turn, or a turn that already resolved.
    private func terminalizeAbandonedUserTurn(_ messageID: UUID) async {
        await ConversationStore.shared.markPendingUserTurn(messageID: messageID, to: "failed")
    }

    private func startConverseHop(transcript: String, attemptID: UInt64) async {
        await ProSubscriptionStore.shared.awaitInitialAccess()
        // The appended user row, visible to the catch below. Nil until the
        // append lands; from then on every exit that is not a dispatch has to
        // settle it (see `terminalizeAbandonedUserTurn`).
        var appendedUserMessageID: UUID?
        do {
            // CarPlay continuation is EXPLICIT + session-scoped: the scene's
            // picker seeded `sessionConversationID` at session start, and a live
            // voice session keeps that one thread across all turns even under
            // the `alwaysNew` policy (which governs only headless quick
            // captures, not CarPlay). The session lane is in-memory only and
            // never reads or writes the shared quick-capture pointer — see
            // `sessionConversationID`.
            //
            // REORDER (per-conversation routing): resolve-or-mint the conversation
            // FIRST, then route by ITS bound backend. The "New voice chat" path
            // seeded nil → mint a fresh conversation on the DEFAULT backend; an
            // existing thread routes to the gateway it was created with.
            let conversationID: UUID
            let snapshot: SettingsManager.RemoteAgentSnapshot
            let token: String
            // The bound gateway ref, hoisted from whichever fork resolves below —
            // drives the history assembler's image-history-policy lookup.
            let boundRef: RemoteAgentRef?
            if let existing = sessionConversationID {
                conversationID = existing
                let bound = try? await ConversationStore.shared.fetchConversation(id: existing)
                guard isCurrentListen(attemptID) else { return }
                let rawBackend = bound?.backend
                boundRef = RemoteAgentRef(rawString: rawBackend ?? "")
                // Record it BEFORE anything below can throw, so this turn's
                // spoken failure answers for the AI it actually routed to.
                sessionBoundRef = boundRef
                // Hoisted out of the `guard let` so the staleness check sits
                // BETWEEN the suspension and the refusal it guards: a snapshot
                // that resolves to nil for a session the driver already ended
                // must not speak, and must not end whatever session replaced it.
                let boundSnapshot = await SettingsManager.shared.remoteAgentSnapshot(forConversationBackend: rawBackend ?? "")
                guard isCurrentListen(attemptID) else { return }
                guard let resolved = boundSnapshot else {
                    // Unknown raw OR unconfigured bound backend (Decision B — no
                    // silent reroute). This thread is BOUND to its gateway, so
                    // the line names the CHAT, not the default: "set up your
                    // personal AI" is false for a driver with five working
                    // gateways, and offering to re-point would break the
                    // per-conversation binding. Starting a new chat is the exit.
                    // xcstrings
                    endSession(
                        speak: String(localized: "This chat's AI isn't available on your iPhone. Start a new chat to use another one.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                    )
                    return
                }
                snapshot = resolved
                // Keyless (`.none`) routes with no token; `.bearer` requires one
                // (fail closed — never keyless on a missing token).
                if !CoordinatorTasks.permits(bound, snapshot: snapshot)
                    || (snapshot.authScheme.requiresToken && (snapshot.token?.isEmpty ?? true)) {
                    // xcstrings
                    endSession(
                        speak: String(localized: "This chat's AI isn't available on your iPhone. Start a new chat to use another one.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                    )
                    return
                }
                token = snapshot.token ?? ""
            } else {
                // NEW-conversation mint: route on the session's effective ref
                // (the scene's session-local override for this drive, else the
                // iPhone's device-local default), captured at `beginSession`.
                // NEVER reads the global default here so a CarPlay gateway switch
                // can't leak to the phone/iPad/Mac. Fallback to the device-local
                // default only if (defensively) no ref was stashed.
                // ONE resolve for this branch — it supplies both the device-local
                // fallback pointer and whether that pointer is a placeholder.
                let deviceVerdict = await SettingsManager.shared.resolveDefaultGateway()
                guard isCurrentListen(attemptID) else { return }
                let defaultRef: RemoteAgentRef = sessionDefaultRef ?? deviceVerdict.ref
                boundRef = defaultRef
                // Same reason as the resumed-thread fork above.
                sessionBoundRef = defaultRef
                // The roster, fetched ONCE for this branch, so a refusal can name
                // the gateway the driver actually chose — including a custom
                // they have since retired, which the roster still resolves.
                let mintRoster = await SettingsManager.shared.gatewayBadgeRoster()
                guard isCurrentListen(attemptID) else { return }
                // A pointer the APP parked after a Forget is a placeholder, not a
                // gateway anyone picked, so a refusal about it drops the name and
                // speaks the unnamed sentence — the same collapse the phone, the
                // wrist and the headless lanes make. Scoped to the pointer the
                // verdict describes: a driver's own in-car pick is a choice, and
                // keeps its name even while the phone's default is parked.
                let mintName: String? =
                    (deviceVerdict.pointerIsParked && defaultRef == deviceVerdict.ref)
                    ? nil
                    : RemoteAgentRefMetadata.shortDisplayName(for: defaultRef, customs: mintRoster)
                // Hoisted for the same reason as the bound fork's snapshot above.
                let defaultSnapshot = await SettingsManager.shared.remoteAgentSnapshot(for: defaultRef)
                guard isCurrentListen(attemptID) else { return }
                guard let resolved = defaultSnapshot else {
                    // NEW chat, so the default IS the problem — named when the
                    // driver or the user chose it, UNNAMED when the pointer is the
                    // placeholder the app parked (see `mintName` above; a nil
                    // there speaks "Conduck doesn't know which AI to use"). This
                    // is the one surface where the sentence is heard rather than
                    // read, so do not simplify `mintName` into a plain
                    // `shortDisplayName(for:customs:)` — that blames the driver
                    // aloud for a gateway nobody picked. The chooser is one tap away on
                    // the screen they are already looking at, which is what both
                    // phrasings point at.
                    speakErrorAndEnd(.remoteAgentDefaultNeedsSetup(gatewayName: mintName))
                    return
                }
                snapshot = resolved
                // Validate the default ref's auth BEFORE minting — a `.bearer`
                // URL-but-no-token default must take the not-configured error path
                // WITHOUT minting a stray empty thread. `.none` (keyless) mints on
                // URL alone (fail closed: keyless never inferred from a nil token).
                if snapshot.authScheme.requiresToken, (snapshot.token?.isEmpty ?? true) {
                    speakErrorAndEnd(.remoteAgentDefaultNeedsSetup(gatewayName: mintName))
                    return
                }
                token = snapshot.token ?? ""
                let fresh = try await ConversationStore.shared.createConversation(
                    backend: defaultRef.rawString
                )
                guard isCurrentListen(attemptID) else { return }
                conversationID = fresh.id
                // Bind the session to the fresh mint so every follow-up turn
                // continues THIS thread. In-memory only — the relaunch reply
                // path rides the converse task metadata, and a relaunched
                // process can't resume a live session anyway.
                sessionConversationID = fresh.id
            }

            // Append the user turn FIRST (store is authoritative even if the
            // reply never lands). `sourceDevice "carplay"`. `status: "sending"`
            // so `CarPlayConverseUploader` can flip it to `sent`/`failed` — a
            // nil status was invisible to `markPendingUserTurns`, leaving a
            // dropped turn looking delivered on every surface.
            let userRecord = try await ConversationStore.shared.appendMessage(
                role: "user",
                text: transcript,
                conversationID: conversationID,
                sourceDevice: "carplay",
                status: "sending"
            )
            appendedUserMessageID = userRecord.id
            // FROM HERE DOWN THE ROW EXISTS, so every abandonment exit settles
            // it. `status: "sending"` has exactly one writer — the uploader —
            // and a hop that returns above `uploadConverse` creates none, so
            // the phone would render an unresolved send with no Retry until the
            // next launch sweep. See `terminalizeAbandonedUserTurn`.
            guard isCurrentListen(attemptID) else {
                await terminalizeAbandonedUserTurn(userRecord.id)
                return
            }

            // Capture the exact READY file lane BEFORE history assembly. The
            // same immutable identity decides which historical storedKeys may
            // ride, gates the newest-turn outbox location, and pins
            // later output recovery.
            let fileTransferLane = await SettingsManager.shared
                .fileTransferReadySnapshot(for: snapshot.ref)
            guard isCurrentListen(attemptID) else {
                await terminalizeAbandonedUserTurn(userRecord.id)
                return
            }

            // Shared history assembler — also resolves prior-turn image bytes
            // (CarPlay was image-blind before) + the bound ref's
            // image-history policy. A throw rides the surrounding do/catch
            // (mapped + spoken), exactly like the previous `fetchMessages`.
            let assembledHistory = try await ConversationHistoryAssembler.assemble(
                conversationID: conversationID,
                excludingUserMessageID: userRecord.id,
                excludingNewUserText: transcript,
                boundRef: boundRef,
                dispatchFileLaneID: fileTransferLane?.durableLaneID
            )
            guard isCurrentListen(attemptID) else {
                await terminalizeAbandonedUserTurn(userRecord.id)
                return
            }
            let priorTurns = assembledHistory.turns

            // Mint the turn token: the converse delegate carries it so a stale
            // reply (session moved on / ended) never speaks.
            //
            // THE DISPATCH CARRIES THE MINTED TOKEN, not a re-read of
            // `currentTurnToken`. `endSession` zeroes that property before
            // cancelling, and awaits still separate this line from the upload —
            // so re-reading it handed the uploader the `0` sentinel for a turn
            // the driver had just ended, which is the one value that matches no
            // cancel claim and no in-flight lookup. The turn then dispatched
            // into a dead session and could never be cancelled afterwards.
            let dispatchTurnToken = Self.mintTurnToken()
            currentTurnToken = dispatchTurnToken

            // Register the attempt with the uploader for exactly as long as it
            // can still ask whether it was cancelled — mint to hop exit.
            //
            // The cancel mark is bounded by AGE (`cancelClaimCeiling`), and the
            // oldest mark is normally an orphan but is also precisely the mark
            // of the turn that has been suspended since before every other one
            // started. On a long drive, thirty-two later cancellations evicted
            // it and this turn resumed to find no claim in front of it. The
            // registration is what tells the ceiling which marks are provably
            // orphaned; the `defer` is what makes the answer stop being "no".
            //
            // AT THE MINT, not at the `uploadConverse` call: two suspensions
            // sit between them, and the executor hop into the uploader is a
            // third. Paired unconditionally — dispatched, refused or thrown,
            // the hop's exit is the fact that retires the token.
            CarPlayConverseUploader.shared.beginPendingDispatch(turnToken: dispatchTurnToken)
            defer { CarPlayConverseUploader.shared.endPendingDispatch(turnToken: dispatchTurnToken) }

            // Revalidate the SAME ready physical lane immediately before
            // enqueue. Never replace A with whatever lane now occupies this
            // gateway slot; a removal/repoint leaves this turn failed instead
            // of exposing A-owned history or promising output on B.
            if let fileTransferLane {
                // Hoisted out of the `guard let` for the same reason as the two
                // gateway snapshots above: the staleness check has to sit
                // BETWEEN the suspension and the refusal it guards.
                let revalidated = await SettingsManager.shared
                    .fileTransferReadySnapshot(for: snapshot.ref)
                guard isCurrentListen(attemptID) else {
                    await terminalizeAbandonedUserTurn(userRecord.id)
                    return
                }
                guard let currentLane = revalidated,
                      currentLane.durableLaneID == fileTransferLane.durableLaneID,
                      currentLane.identitySignature == fileTransferLane.identitySignature else {
                    throw AppError.fileTransferNotConfigured
                }
            }

            // Name THIS turn's output box here rather than inside the uploader:
            // the uploader receives only the lane's opaque identity, while this
            // caller holds the whole snapshot — the credential the absence
            // assertion needs. Hoisted AFTER the revalidation above so the
            // folder is named on the lane this turn actually dispatches over.
            //
            // The typed outcome is not read, and must not be acted on HERE of
            // all places: CarPlay has one line of text and a voice, and a
            // file-server diagnosis belongs on neither while someone is driving.
            // The phone's thread renders it after the fact, derived from the
            // lane's live witness health.
            let outboxKey = await BackgroundFileTransfer.mintOutboxKey(
                conversationID: conversationID,
                snapshot: fileTransferLane
            ).key

            // THE LAST GATE BEFORE THE WIRE, and the reason the token alone is
            // not one. The mint is several suspensions above `uploadConverse`,
            // and the uploader's pre-dispatch recheck can only answer for the
            // mark that is still there when it runs: a NEWER turn reaching its
            // own recheck first used to prune this token's mark on the way out,
            // and this turn — resumed after the driver's End — then found no
            // claim and uploaded the transcript they had abandoned. The mark is
            // retained now (`CarPlayConverseUploader.consumeCancelClaim`), and
            // this asks the one question a token cannot: whose listen is this.
            guard isCurrentListen(attemptID) else {
                await terminalizeAbandonedUserTurn(userRecord.id)
                return
            }

            // Choose the transport once, against this turn's bound gateway.
            let early = SettingsManager.shared.carPlayStreamsSpeech(for: snapshot.ref)
            awaitingReply = true
            try await CarPlayConverseUploader.shared.uploadConverse(
                backend: snapshot.backend,
                ref: snapshot.ref,
                url: snapshot.url,
                token: token,
                authScheme: snapshot.authScheme,
                model: snapshot.model,
                priorTurns: priorTurns,
                priorTurnShape: assembledHistory.shape,
                newUserText: transcript,
                conversationID: conversationID,
                // Exact per-message status flips (sent/failed/cancelled) — the
                // conversation-wide fallback would alias a concurrent in-app
                // turn in the same thread.
                userMessageID: userRecord.id,
                streamAttemptID: early ? userRecord.deliveryAttemptID : nil,
                fileTransferLaneID: fileTransferLane?.durableLaneID,
                outboxKey: outboxKey,
                turnToken: dispatchTurnToken
            )
        } catch is CancellationError {
            // The driver pressed End while the uploader was at its final
            // boundary, so nothing was dispatched. `endSession` has already torn
            // the session down and spoken its sign-off, and the uploader has
            // already flipped this turn to `failed` for the Retry chip —
            // speaking a failure now would answer an empty seat with a problem
            // nobody has.
            return
        } catch {
            // A throw that lands after the driver ended this listen belongs to
            // nobody: speaking here would answer an empty seat, and — if a Work
            // note started meanwhile — `speakErrorAndEnd` would end THAT session
            // with a chat's failure line.
            //
            // The row settles ABOVE that fork, so both arms — spoken and silent
            // — leave the phone with a Retry chip rather than an unresolved
            // send. A throw is a terminal for this turn whether or not anyone
            // is left in the seat to hear it, and no uploader exists here to
            // flip it (the `CancellationError` arm above is the one case where
            // one already did).
            if let appendedUserMessageID {
                await terminalizeAbandonedUserTurn(appendedUserMessageID)
            }
            guard isCurrentListen(attemptID) else { return }
            // A Work project's refusal (archived, or the free plan's active
            // choice still pending) is not an `AppError` and used to collapse
            // into "couldn't reach your AI" below — a lie about the gateway for
            // a fact about the project. Probe it first and end on ITS line.
            if let phrase = CarPlayProjectRefusalCopy.phrase(for: error) {
                endSession(speak: phrase)
                return
            }
            let mapped = (error as? AppError) ?? .remoteAgentUnreachable
            // The routing forks above set `sessionBoundRef` before anything in
            // this `do` can throw, so the spoken line dispatches on the failing
            // AI's capabilities rather than on the drive's default ref.
            speakErrorAndEnd(mapped, ref: sessionBoundRef)
        }
    }

    // MARK: - Converse-reply routing (called by CarPlayConverseUploader)

    /// Streaming may still be receiving bytes after playback started.
    /// The terminal claim closes on the first result, before any audio
    /// callback can re-enter it. Message persistence lives in the delegate.
    private func acceptsReply(_ token: UInt64?) -> Bool {
        guard sessionActive, awaitingReply, let token, token != 0, token == currentTurnToken else {
            return false
        }
        return state == .processing || (state == .speaking && liveReply != nil)
    }

    private var maySpeak: Bool {
        isSceneActive && (isVoiceModalPresented?() ?? true)
    }

    func handleReplyDelta(_ delta: String, turnToken: UInt64) {
        guard acceptsReply(turnToken) else { return }
        guard maySpeak else {
            // Never omit an arbitrary delta then start speaking mid-word
            // if the template reappears. This session lost its authority.
            endSession(speak: nil, keepDispatched: true)
            return
        }
        if liveReply == nil {
            liveReply = CarPlayReplyStream(start: startStream) { [weak self] in
                self?.replyStarted(turnToken)
            }
        }
        liveReply?.append(delta)
    }

    /// The delegate supplies a timestamp only when it saved the reply.
    /// No save means stop immediately, never invite a duplicate dispatch.
    func handleBackgroundReply(_ reply: String, conversationID: UUID, turnToken: UInt64?, replyStamp: Date?) {
        guard let turnToken, acceptsReply(turnToken) else { return }
        awaitingReply = false
        guard maySpeak, let replyStamp else {
            endSession(speak: nil)
            return
        }

        let completion: CarPlayReplyStream.Completion = { [weak self] terminal in
            self?.replyFinished(terminal, token: turnToken, conversationID: conversationID, replyStamp: replyStamp)
        }
        if liveReply?.finish(reply, completion: completion) == true { return }
        // Complete JSON, no live deltas or no safe early sentence.
        liveReply = nil
        CarPlaySpeechService.shared.speakAgent(reply, onFirstAudio: { [weak self] in
            self?.replyStarted(turnToken)
        }, completion: completion)
    }

    func handleBackgroundError(_ error: AppError, turnToken: UInt64?) {
        guard let turnToken, acceptsReply(turnToken) else { return }
        awaitingReply = false
        guard maySpeak else {
            endSession(speak: nil)
            return
        }
        // A partial answer can sound authoritative. Explicitly tell the
        // driver it was cut short. The exact failure stays on the phone.
        if replyAudioBeganToken == turnToken {
            endSession(speak: Self.replyInterrupted)
        } else {
            speakErrorAndEnd(error, ref: sessionBoundRef)
        }
    }

    private static var replyInterrupted: String {
        String(localized: "carplay.error.replyInterrupted.speak", defaultValue: "The reply was interrupted.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }

    /// The head chunk's synthesis may take seconds. Stay on Thinking until
    /// actual first audio, then paint Replying once for the whole answer.
    private func replyStarted(_ token: UInt64) {
        guard sessionActive, currentTurnToken == token, state == .processing else { return }
        guard maySpeak else {
            endSession(speak: nil, keepDispatched: true)
            return
        }
        replyAudioBeganToken = token
        state = .speaking
        #if CONDUCK_TESTING
        if simulatedVoiceSession { return }
        #endif
        voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.speaking)
    }

    private func replyFinished(_ terminal: SpeakTerminal, token: UInt64, conversationID: UUID, replyStamp: Date) {
        guard sessionActive, currentTurnToken == token else { return }
        guard maySpeak else {
            endSession(speak: nil)
            return
        }
        // Settle once. A saved reply and an actual, complete playback
        // are BOTH required for this aural read marker. Stamp exactly
        // this reply, leaving a newer tail unread.
        let wasLive = liveReply != nil
        liveReply = nil
        if terminal == .finished, replyAudioBeganToken == token {
            ReadStateStore.shared.markViewed(conversationID, lastActivityAt: replyStamp)
        } else if terminal == .incomplete, wasLive {
            endSession(speak: Self.replyInterrupted)
            return
        }
        currentTurnToken = 0
        replyAudioBeganToken = nil
        if isMicMuted {
            state = .muted
            voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.muted)
        } else {
            let listen = listenAttemptID
            Task { await self.reArmAfterSettle(expectedListenID: listen) }
        }
    }

    /// Wait `carPlayHFPSettleDelay` (~300 ms) for the playback→capture HFP route
    /// to settle (skipping crashes engine.start()
    /// with FourCC '!obj'/560947818; '!int' is the different 560557684), then
    /// re-arm the mic for the follow-up turn.
    ///
    /// `expectedListenID`, when supplied, is the listen the caller was acting
    /// for. The settle delay is a suspension point like any other, so a caller
    /// whose flow has been superseded must not re-arm on the way out — this is
    /// the last of the four hops that check it. Callers with no listen in hand
    /// (the reply loop, unmute) pass nil.
    private func reArmAfterSettle(expectedListenID: UInt64? = nil) async {
        guard sessionActive else { return }
        try? await Task.sleep(for: .seconds(Constants.carPlayHFPSettleDelay))
        guard sessionActive else { return }
        // A Work note is ONE-SHOT and never re-arms. The reply loop's re-arm
        // carries no listen id and re-checks only `sessionActive`, so a chat
        // ended during its sign-off and a Work note started at once could in
        // theory be re-armed into — a second listen inside a note that already
        // has its recording.
        guard sessionDestination == .chat else { return }
        // (d) After the settle delay, immediately before re-arming.
        if let expectedListenID, listenAttemptID != expectedListenID { return }
        // Muted during the settle window — hold passive on `.muted`, don't re-arm.
        guard !isMicMuted else {
            state = .muted
            voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.muted)
            return
        }
        // Self-heal: never re-listen if the voice modal is no longer on screen.
        // A dismiss that bypassed `endSession` (system/user pop, dropped
        // `templateDidDisappear`) would otherwise leave the loop recording behind
        // the picker. If the modal is gone, end the session instead of re-arming.
        guard isVoiceModalPresented?() ?? true else {
            endSession(speak: nil)
            return
        }
        // Go `.speaking → .recording` DIRECTLY — do NOT route through `.idle`.
        // Under the modal model `.idle` means "session ended → dismiss the voice
        // modal", so a transient inter-turn `.idle` would wrongly dismiss the
        // template (and flicker the UI) mid-session. `startListening` only guards
        // on `sessionActive`, so skipping `.idle` is safe; it sets `.recording`.
        await startListening(isFollowUp: true)
    }

    // MARK: - Error TTS + session end

    /// Map an `AppError` to a driver-safe spoken phrase, speak it, then end the
    /// session (no re-arm — an error ends the conversation).
    ///
    /// VOCABULARY, because everything here is SPOKEN: no line may say "gateway"
    /// and none may say "personal AI". "Gateway" is retained only on the
    /// self-hosted setup and troubleshooting screens, where it matches the
    /// `openclaw.json` keys the user hand-edits; a driver on the hosted lane
    /// runs no gateway, and the adjective in "your personal AI" claims a
    /// privacy posture a third-party routing service cannot honour. These lines
    /// name the CLASS — "your AI" — which is true on all four lanes.
    ///
    /// `ref` is the AI this turn actually dispatched over, and the arms that need
    /// it dispatch on CAPABILITY through `RemoteAgentFailureContext` — never on
    /// hosted-vs-self-hosted, which gets the model arms exactly backwards
    /// (OpenClaw and Hermes are self-hosted AND hide the model field). It is
    /// OPTIONAL because two call sites genuinely have no gateway in hand — the
    /// STT hop's catch, where the failing machine is the speech provider — and
    /// `nil` resolves to `.neutral`, i.e. the wording this switch already spoke.
    private func speakErrorAndEnd(_ error: AppError, ref: RemoteAgentRef? = nil) {
        let context = RemoteAgentFailureContext.resolve(ref)
        let phrase: String
        switch error {
        case .noSpeechDetected:
            // xcstrings
            phrase = String(localized: "Didn't catch that — try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .audioInvalid, .audioTooLarge, .audioProcessingFailed, .audioMissingData:
            // xcstrings
            phrase = String(localized: "Couldn't save — try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .speechPermissionDenied:
            // xcstrings: watch-stt-fix
            phrase = String(localized: "Speech Recognition is off. Allow it in iPhone Settings under Privacy and Speech Recognition.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .sttAuthFailed:
            // xcstrings
            phrase = String(localized: "STT key isn't working. Update it in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .sttMissingAPIKey:
            // xcstrings
            phrase = String(localized: "Add your STT key in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .appleSpeechModelNotInstalled:
            // xcstrings: stt-dictation-default
            phrase = String(localized: "On-device voice isn't ready. Open Conduck on your iPhone to set it up.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .sttQuotaExceeded:
            // xcstrings
            phrase = String(localized: "STT quota is exhausted. Top up with your provider.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .sttTooManyRequests:
            // xcstrings
            phrase = String(localized: "Too many requests — try again in a moment.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .remoteAgentDefaultNeedsSetup(let name):
            // Driver-safety rule the certificate arms below already state: say
            // which problem it is, then stop. A driver cannot act on a vague
            // line and must not be invited to fiddle with a phone — so this
            // points at the CarPlay list, which is already on the screen in
            // front of them, rather than at the iPhone.
            if let name {
                // xcstrings
                phrase = String(localized: "Your default AI, \(name), isn't available. Choose another from the list.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            } else {
                // xcstrings
                phrase = String(localized: "Conduck doesn't know which AI to use. Choose one from the list.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            }
        case .remoteAgentNotConfigured:
            // xcstrings
            phrase = String(localized: "setup.requiredOnPhone", defaultValue: "Set up your AI on iPhone first.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .remoteAgentAuthFailed:
            // xcstrings
            phrase = String(localized: "carplay.error.authFailed.speak", defaultValue: "Your AI refused the key. Update it in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .remoteAgentCertMismatch, .sttCustomCertMismatch, .ttsCustomCertMismatch:
            // Driver-safe brevity argues for a SHORT line, not a vague one. The
            // shared compact form names the risk and points at the phone — the
            // same words the wrist speaks, so one cause keeps one wording.
            //
            // All three lanes speak it, mirroring the untrusted arm below: the
            // alternative is `default:` — "Something went wrong. Try again." —
            // which invites a retry on a terminal refusal AND drops the one
            // thing the driver must hear, that the connection may be
            // intercepted. The shared line is NEUTRAL about which machine it
            // means ("this server"), which is what makes one wording correct on
            // all three lanes — a custom voice endpoint is a different server
            // from the gateway, and this arm cannot tell the driver which.
            phrase = CertificateTrustCopy.pinMismatchRefusalCompact
        case .remoteAgentCertUntrusted, .sttCustomCertUntrusted, .ttsCustomCertUntrusted:
            // Spoken, so the full remedy would be unusable at the wheel — the
            // shared compact form says WHICH problem it is and stops. The named
            // routes to a trusted certificate wait on the phone, where the
            // driver can act on them.
            phrase = CertificateTrustCopy.untrustedRefusalCompact
        case .remoteAgentCertKeyUnpinnable, .sttCustomCertKeyUnpinnable, .ttsCustomCertKeyUnpinnable:
            // Spoken apart from the mismatch arm above, not folded into it: this
            // verdict is reached only AFTER system trust passed, so the
            // certificate is valid and nothing is intercepting anything. Speaking
            // the interception warning at a driver whose only problem is a key
            // algorithm Conduck can't hash is a false alarm on the one line that
            // must never cry wolf. `default:` is just as wrong — "Something went
            // wrong. Try again." invites a retry on a terminal refusal.
            phrase = CertificateTrustCopy.keyUnpinnableRefusalCompact
        case .remoteAgentStreamInterrupted:
            phrase = Self.replyInterrupted
        case .remoteAgentStreamingUnsupported:
            phrase = String(localized: "remoteAgent.error.streamingUnsupported", defaultValue: "Streaming isn’t available for this request.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .remoteAgentTimeout, .remoteAgentUnreachable:
            // xcstrings
            phrase = String(localized: "error.unreachable.retry", defaultValue: "Couldn't reach your AI. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .remoteAgentServerError, .remoteAgentInvalidResponse:
            // xcstrings
            phrase = String(localized: "carplay.error.serverError.speak", defaultValue: "Your AI had trouble replying. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .sttProviderUnreachable, .noInternetConnection, .requestTimeout, .persistentNetworkFailure, .networkError:
            // xcstrings
            phrase = String(localized: "Couldn't reach the server. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .sttServerError:
            // xcstrings
            phrase = String(localized: "STT service is having trouble. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .sttCustomEndpointNotConfigured:
            // Defense in depth — the upload flow already pre-empts custom-active
            // before transcribe; this covers any other path that throws it.
            // xcstrings: hardening
            phrase = String(localized: "Custom voice endpoints aren't available in the car. Pick another provider in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .sttDecodingFailure:
            // Terminal: the provider answered in a shape Conduck can't parse, and
            // it will answer the same way on the next ask. The only lever the
            // driver has is a different provider, which lives on the phone.
            // xcstrings: carplay-terminal
            phrase = String(localized: "Your speech provider sent an unexpected response. Pick another provider in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)

        // ── Gateway verdicts with no lever at the wheel ─────────────────────
        // Each arm below exists for the SAME reason the certificate arms above
        // give: `default:` would speak "Something went wrong. Try again." at a
        // driver whose next ask reaches the identical refusal — the cause
        // dropped AND a retry invited, on a loop that cannot end. Most are
        // terminal (`isRetryable == false`). The 402 and 429 arms are the
        // exception and are named here deliberately: they ARE retryable on the
        // surfaces that own a Retry control, but the car owns none, and neither
        // topping up an account nor sitting out a daily cap is a thing the
        // driver can do at the wheel — so the honest line here is the cause and
        // no invitation. Reached from
        // `CarPlayConverseUploader` via `RemoteAgentStatusMap` (402/429) and
        // `RemoteAgentClient.classifyBodyError` (adapter wire codes + the
        // 400/404/413 heuristics).
        //
        // Wording follows this file's rule: name the problem, then point at the
        // ONE place the driver can act. For the three history-shaped verdicts
        // that place is the car itself — ending the session lands on the
        // list-picker whose first row is "New voice chat", and a fresh thread is
        // exactly what drops the oversized history. Everything else waits on the
        // phone, and the line says so instead of implying a fix at the wheel.
        case .remoteAgentOutOfCredits:
            // xcstrings: carplay-terminal
            phrase = String(localized: "Your AI provider is out of credits. Add credits with your provider.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .remoteAgentRateLimited:
            // Names no remedy at all, deliberately: the fix is TIME, and every
            // phrasing of "wait, then ask again" is a retry invitation wearing a
            // delay. Saying why it happened is the honest stopping point.
            // xcstrings: carplay-terminal
            phrase = String(localized: "Your AI provider is rate-limiting you. Free models often have a daily limit.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .remoteAgentModelUnavailable:
            // Branches on the MODEL POLICY, never on the lane. Where Conduck
            // hides the model field (OpenClaw / Hermes — self-hosted AND
            // `model == .unsupported`), "pick another in Conduck" sends a driver
            // after a control that is on no screen, spoken aloud with nothing to
            // glance back at. There is no lever at the wheel on that lane, so
            // the line states what is true and stops rather than inventing one.
            // "Your server" is accurate for everyone who can reach this branch:
            // customs are `.optional` and take the arm below.
            // xcstrings: carplay-terminal
            if context.userCanChooseModel {
                phrase = String(localized: "That AI model isn't available. Pick another in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            } else {
                phrase = String(localized: "carplay.error.modelUnavailable.speak.serverChosen", defaultValue: "The model your server chose isn't available.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            }
        case .remoteAgentModelRequired:
            // Same inversion, same dispatch. Reached from
            // `RemoteAgentClient.classifyBodyError`'s body heuristics on
            // 400/404/413/422, which are NOT gated by lane — a self-hosted
            // gateway whose upstream demands a model raises it — so the
            // model-hidden lane really does hear this one.
            // xcstrings: carplay-terminal
            if context.userCanChooseModel {
                phrase = String(localized: "carplay.error.modelRequired.speak", defaultValue: "Your AI needs a model name. Set one in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            } else {
                phrase = String(localized: "carplay.error.modelRequired.speak.serverChosen", defaultValue: "Your server needs a default model.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            }
        case .remoteAgentContextTooLong:
            // Deliberately UNBRANCHED, unlike 55 and 60 above: "the model" here
            // is the cause, not a control, and the remedy it names — start a new
            // voice chat — is one tap away on every lane (ending the session
            // lands on the picker whose first row is "New voice chat").
            // xcstrings: carplay-terminal
            phrase = String(localized: "This chat got too long for the model. Start a new voice chat.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .remoteAgentImageTooLarge:
            // CarPlay attaches nothing itself — the offending image rides in the
            // client-owned history this session replays, so a new thread is the
            // whole fix and it is one tap away on the screen the driver is about
            // to land on.
            // xcstrings: carplay-terminal
            phrase = String(localized: "carplay.error.imageTooLarge.speak", defaultValue: "A photo in this chat was too large for your AI. Start a new voice chat.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .remoteAgentVisionUnsupported:
            // Same history shape as the arm above. "Couldn't use a photo" rather
            // than "can't read images": the client cannot tell the adapter from
            // the engine, so it never attributes the decline.
            // xcstrings: carplay-terminal
            phrase = String(localized: "carplay.error.visionUnsupported.speak", defaultValue: "Your AI couldn't use a photo in this chat. Start a new voice chat.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .fileTransferNotConfigured:
            // Thrown by this file's own pre-enqueue lane revalidation when the
            // ready file lane was removed or repointed mid-turn. Terminal for
            // this session; the lane is rebuilt on the phone.
            // xcstrings: carplay-terminal
            phrase = String(localized: "carplay.error.fileTransferNotConfigured.speak", defaultValue: "File transfer isn't set up. Check it in Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        default:
            // The catch-all stays, and it asks the taxonomy instead of assuming.
            //
            // "Try again." is genuinely RIGHT for what actually lands here now:
            // `.unknown`, `.apiFailure` (the status map's fallback for an HTTP
            // code nobody specialised) and the transport blips — all retryable,
            // all plausibly different on the next ask.
            //
            // It is wrong for anything terminal, and the arms above cover only
            // the terminal codes reachable TODAY. A case added to `AppError`
            // later inherits this arm silently — which is precisely how a
            // terminal verdict acquired a retry invitation here in the first
            // place. So the split is made by `isRetryable`, the same property
            // every other surface gates on: an unrecognised terminal failure
            // degrades to a vague-but-honest line rather than a promise the
            // request cannot keep. Named arms above stay copy choices (that is
            // why `.noSpeechDetected` may still say "try again" — a re-ask there
            // carries different audio and really can succeed); this arm is the
            // safety net under them.
            if error.isRetryable {
                // xcstrings
                phrase = String(localized: "Something went wrong. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            } else {
                // xcstrings: carplay-terminal
                phrase = String(localized: "Something went wrong. Check Conduck on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            }
        }
        endSession(speak: phrase)
    }

    // MARK: - Audio-session deactivation (the deactivate-once chokepoint)

    /// Deactivate the CarPlay audio session EXACTLY ONCE per session.
    /// Idempotent — guarded by `audioActivated`, so a second call is a no-op.
    /// This is the SINGLE place that calls `CarPlayAudioSession.deactivate()`
    /// and flips `audioActivated = false`.
    ///
    /// Foreground terminal paths deactivate via the scene delegate's
    /// `dismissTemplate` completion (AFTER the voice modal is gone — never
    /// before, or the synchronous deactivate races the scene teardown and the
    /// app falls to the CarPlay dashboard). Background/disconnect paths call
    /// this DIRECTLY (a dismiss completion may never fire while backgrounded);
    /// because it's idempotent, a later dismiss-completion call is a safe no-op.
    func deactivateAudioSession() {
        guard audioActivated else { return }
        do {
            try CarPlayAudioSession.deactivate()
        } catch {
            // A failed/incomplete deactivate must not look clean to the next
            // session — surface it (the next cold-start activates + the
            // retry/recovery path re-asserts a wedged route from scratch).
            Self.log.error("CarPlay deactivate failed: \(Self.audioDiag(error), privacy: .public)")
        }
        audioActivated = false
    }

    // MARK: - Session end (drives the dismiss → deactivate chain)

    /// End the session: cancel any in-flight converse, tear down capture, and
    /// drive the state machine to `.idle` — which the scene observer turns into
    /// `ensureVoiceDismissed` → `dismissTemplate` → `deactivateAudioSession()`
    /// (the audio is freed in the dismiss completion, AFTER the modal is gone).
    ///
    /// Audio is NEVER deactivated inline on this foreground path (doing so before
    /// the dismiss is the "End exits to the dashboard" bug): freeing the car
    /// radio is owned by the dismiss completion. Background/disconnect callers
    /// free audio DIRECTLY via `deactivateAudioSession()` (see
    /// `setSceneActive(false)` / `teardown()`), because no dismiss completion
    /// fires while backgrounded.
    ///
    /// If `speak` is non-nil, speak it FIRST (the voice modal stays presented
    /// during the sign-off / error TTS) and set `state = .idle` ON COMPLETION,
    /// so the dismiss + deactivate happen only after the TTS finishes.
    /// Idempotent — a second call is a no-op (guards on `sessionActive`).
    private func endSession(speak: String?, keepDispatched: Bool = false) {
        guard sessionActive else { return }
        awaitingReply = false
        liveReply?.cancel()
        liveReply = nil
        // Kill any in-flight reply TTS at the terminal chokepoint, BEFORE the
        // teardown below — every session end funnels through here (End button,
        // backgrounding, disconnect, timeouts, errors). Load-bearing for the
        // CHUNKED reply path: unlike a single already-started blob, the chunk
        // queue keeps fetching tail chunks and STARTING new per-chunk players
        // on its own — left alive across a background/disconnect end it would
        // issue cloud synth calls and initiate audio AFTER
        // `deactivateAudioSession()` (unsolicited audio over Maps, implicit
        // session re-activation). The sign-off/error arm below runs
        // after this cancel, so a non-nil `speak` still plays.
        CarPlaySpeechService.shared.cancel()
        sessionActive = false
        // Keep the process-wide mirror in lockstep (see `anySessionActive`).
        Self.anySessionActive = false
        isMicMuted = false
        // Session over → its conversation binding + effective-ref capture die
        // with it (the next session re-seeds via `beginSession(conversationID:defaultRef:)`).
        // `sessionBoundRef` clears here too: `speakErrorAndEnd` resolves its
        // phrase BEFORE calling this, so nothing downstream still needs it.
        sessionConversationID = nil
        sessionDefaultRef = nil
        sessionBoundRef = nil
        // Back to the destination that has to be asked for. A Work note that
        // left this set would aim the NEXT session — started from "New voice
        // chat" — at the desk, and a conversation the driver expects an answer
        // to would silently become a note.
        sessionDestination = .chat

        // Retire the session's listen lineage. Without this, a stale STT
        // result captured under the dying session's last `listenAttemptID`
        // could still match during the window between the next session's
        // `beginSession` and its first `startListening` bump — and act on it.
        listenAttemptID &+= 1

        // End stops the request. Maps detaches the speaker but allows a
        // dispatched reply to land. Neither permits starting a late POST.
        let token = currentTurnToken
        currentTurnToken = 0
        replyAudioBeganToken = nil
        if token != 0 {
            replyOwner.cancel(turnToken: token, keepDispatched: keepDispatched)
        }
        replyOwner.setActiveService(nil)

        invalidateTimers()
        endBackgroundTask()
        tearDownCapture()
        // Delete any orphaned partial-capture temp file (audio cleanup). The
        // End button (`endFromButton`) and the cold-connect initial-silence
        // timeout reach this terminal path directly from `.recording` with a live
        // `.caf` still on disk; every other discard path already removed it, so
        // this is a no-op there. `tearDownCapture()` above stopped the tap first.
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
        }
        recordingStartedAt = nil
        recordingURL = nil

        if let speak, !speak.isEmpty {
            #if CONDUCK_TESTING
            if simulatedVoiceSession {
                announcementForTesting = speak
                state = .idle
                return
            }
            #endif
            // Keep the voice modal presented while the sign-off / error TTS
            // plays; only on completion drop to `.idle` → dismiss → deactivate.
            state = .speaking
            voiceControlTemplate.activateVoiceControlState(withIdentifier: VoiceState.speaking)
            CarPlaySpeechService.shared.speak(speak) { [weak self] in
                self?.state = .idle
            }
        } else {
            // No TTS → straight to `.idle`; the observer dismisses the modal and
            // the dismiss completion deactivates the audio session.
            state = .idle
        }
    }

    // MARK: - Timers

    private func invalidateTimers() {
        recordingMaxDurationTimer?.invalidate()
        recordingMaxDurationTimer = nil
        // Bumps the generation as well, so a timeout task already sitting in
        // the main-actor queue is disarmed too. Mute in particular relies on
        // this: a muted session must never be signed off for not talking, and
        // invalidating the `Timer` alone would not have been enough.
        invalidateSilenceTimer()
    }

    // MARK: - Background task (STT hop only — g11)

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "carplay-stt-hop"
        ) { [weak self] in
            Task { @MainActor in
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        let task = backgroundTask
        if task != .invalid {
            backgroundTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    // MARK: - Audio interruption

    private func setupInterruptionObserver() {
        interruptionObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main,
            using: { [weak self] notification in
                // Delivery is already pinned to .main. A second queued hop
                // could stop a newer session and let the next chunk start
                // while this one is being interrupted.
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                MainActor.assumeIsolated { self?.handleInterruption(type) }
            }
        ))
    }

    /// DIAGNOSTIC (CarPlay dashboard-fall): log every audio route change with
    /// its reason + the resulting route + current state. Log-only — no behavior
    /// change. Lets the next run show whether a route renegotiation precedes a
    /// `sceneWillResignActive` at TTS-start.
    private func setupRouteChangeObserver() {
        routeChangeObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main,
            using: { [weak self] notification in
                let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 99
                let session = AVAudioSession.sharedInstance()
                let outs = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
                let ins = session.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ",")
                Task { @MainActor in
                    // A dead instance stays silent: the multiplied `state=nil`
                    // stream from leaked observers buried the live instance's
                    // line (and was the fingerprint of the observer leak the
                    // NotificationToken wrapper now closes).
                    guard let self else { return }
                    Self.log.info("ROUTE CHANGE reason=\(reasonRaw, privacy: .public) state=\(String(describing: self.state), privacy: .public) outs=[\(outs, privacy: .public)] ins=[\(ins, privacy: .public)]")
                }
            }
        ))
    }

    // MARK: - Media-services reset (mediaserverd torn down)

    /// Recover from a `mediaserverd` reset. After the `Connection invalidated` /
    /// `IPCAUClient can't connect` cascade (which a failed `engine.start()` over
    /// CarPlay can trigger), the capture engine + speech synthesizers are zombie
    /// objects — every subsequent session fails until they are recreated. Apple's
    /// contract: dispose all audio objects on reset and rebuild before reuse.
    private func setupMediaResetObserver() {
        mediaResetObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main,
            using: { [weak self] _ in
                Task { @MainActor in
                    self?.handleMediaServicesReset()
                }
            }
        ))
    }

    private func handleMediaServicesReset() {
        Self.log.error("Media services were reset — disposing audio + ending session")
        // Drop the (now-invalid) capture engine + speech objects so the NEXT
        // session activates + builds fresh ones. `audioActivated = false` forces
        // a clean re-activation (the system already tore the session down, so the
        // dismiss-completion deactivate would be a no-op anyway).
        tearDownCapture()
        CarPlaySpeechService.shared.resetForMediaServicesReset()
        audioActivated = false
        // End the live session SILENTLY — the driver taps again for a fresh,
        // cleanly-activated session. Mid-reset recovery is not attempted (the
        // audio stack is being rebuilt by the system).
        if sessionActive {
            endSession(speak: nil)
        }
    }

    func handleInterruption(_ type: AVAudioSession.InterruptionType) {
        Self.log.info("INTERRUPTION type=\(type.rawValue, privacy: .public) state=\(String(describing: self.state), privacy: .public)")
        switch (type, state) {
        case (.began, .recording):
            // Phone call / Siri / nav prompt arrived while recording — upload
            // whatever landed (truncated transcript beats a discarded partial).
            Task { await self.endRecordingForUpload() }
        case (.began, .speaking):
            endFromButton()
        case (.began, .processing) where awaitingReply:
            // No suspended voice queue may resume or re-arm the microphone
            // after Siri, a call or another interruption takes the route.
            endFromButton()
        default:
            // `.ended` — do not auto-resume.
            break
        }
    }
}

#endif
