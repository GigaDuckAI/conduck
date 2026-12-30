// SPDX-License-Identifier: Apache-2.0

import Foundation
import UserNotifications
import WatchKit

/// Background URLSession uploader for the watchOS STT pipeline.
/// Fallback used when the foreground client fails (timeout, app suspended).
/// The system daemon owns the upload, so progress continues even after the
/// app suspends (user lowers wrist).
///
/// AUDIO-CLEANUP MANDATE (load-bearing): the original captured audio file
/// AND the multipart-body temp file MUST both be deleted from disk on SUCCESS
/// or FAILURE. Audio path is recovered via `task.taskDescription` in the
/// `didCompleteWithError` delegate; multipart-body path is tracked in
/// `multipartTempFiles`. Both removals run in a single `defer` so a thrown
/// decode/parse error inside the completion handler cannot bypass them.
/// Every session created below specifies the main delegate queue. Keep the
/// delegate, cancellation and speech callbacks on that same serial executor.
@MainActor
final class WatchAudioUploader: NSObject, @preconcurrency URLSessionDataDelegate {
    static let shared = WatchAudioUploader()
    /// Background URLSession identifier — identity namespace + frozen
    /// `.watch.stt` suffix.
    /// MUST match the identifier passed to `.backgroundTask(.urlSession(...))`
    /// in `ConduckWatchApp.swift`, otherwise the system never wakes the
    /// app for completion delivery.
    nonisolated static let sessionIdentifier = Constants.identityNamespace + ".watch.stt"

    /// Background URLSession identifier for the agent converse hop
    /// (`POST /v1/chat/completions`). Distinct from `.watch.stt` so STT and
    /// converse deliveries never cross-talk; the delegate routes by session
    /// identity (`session === converseSession`). MUST match the second
    /// `.backgroundTask(.urlSession(...))` handler in `ConduckWatchApp.swift`.
    nonisolated static let converseSessionIdentifier = Constants.remoteAgentWatchConverseSessionIdentifier

    /// Which background session a `.backgroundTask(.urlSession)` wake targets.
    /// Keys the drain-waiter bookkeeping below — the Watch has TWO background
    /// sessions, unlike the single-session iOS `BackgroundRemoteAgent`.
    enum BackgroundWake {
        case stt
        case converse
    }

    /// Registry key for every per-task dictionary below.
    ///
    /// LOAD-BEARING that it is not a bare `taskIdentifier`: that value is unique
    /// only WITHIN one `URLSession` (both sessions number their tasks from 1),
    /// and this ONE delegate serves BOTH background sessions. A bare `Int` key
    /// therefore let an STT task and a converse task alias each other — cross-
    /// feeding response bytes into one buffer (both bodies then fail to decode),
    /// summing both bodies against the ONE over-cap ceiling, and letting an STT
    /// enqueue overwrite a live converse task's tracked body-file URL (deleting
    /// the wrong temp file, and flipping the `.cancelled` disambiguation the
    /// converse verdict reads out of `multipartTempFiles`). The sibling iOS
    /// lanes need no such key because each owns exactly one session.
    ///
    /// The two id spaces align easily in practice: they are staggered on the
    /// steady-state STT→converse chain, but a background relaunch re-numbers
    /// only the session that has no resurrected tasks, so a fresh STT task 1
    /// meets a resurrected converse task 1.
    private struct TaskKey: Hashable {
        let wake: BackgroundWake
        let id: Int
        // Every foreground session starts at task 1. Include the session
        // identity even for overlapping late cancels in the same thread.
        var liveSession: ObjectIdentifier? = nil
    }

    private func key(for session: URLSession, task: URLSessionTask) -> TaskKey {
        if session === backgroundSession { return TaskKey(wake: .stt, id: task.taskIdentifier) }
        return TaskKey(wake: .converse, id: task.taskIdentifier,
                       liveSession: session === converseSession ? nil : ObjectIdentifier(session))
    }

    private var streams: [TaskKey: WatchReplyStream] = [:]

    /// Per POST so connection reuse can never skip a different ref's pin.
    /// The same delegate handles trust, response limits and persistence.
    private func makeLiveSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Constants.remoteAgentConverseRequestTimeout
        config.timeoutIntervalForResource = Constants.remoteAgentConverseResourceTimeout
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    /// Accumulated response data per task.
    /// MAIN-CONFINED: mutated from the MainActor upload entry points
    /// and from the delegate callbacks, which all sessions deliver on
    /// `OperationQueue.main` (see the session initializers) — one serial queue
    /// for every access. The iOS counterpart (`BackgroundSTT`) confines on a
    /// private queue instead because it is explicitly `nonisolated`; here the
    /// main queue IS the class's isolation, so it's the correct single queue.
    /// Bounded by `Constants.maxBackgroundResponseBytes` — see `overCapTaskKeys`.
    private var responseData: [TaskKey: Data] = [:]

    /// Multipart-body temp files to clean up after upload completes
    /// (separate from the captured audio file recovered via `taskDescription`).
    /// MAIN-CONFINED — same contract as `responseData` above.
    private var multipartTempFiles: [TaskKey: URL] = [:]

    /// Tasks whose response body exceeded `Constants.maxBackgroundResponseBytes`
    /// and were cancelled for it. Recorded BEFORE `cancel()` and consumed by
    /// `didCompleteWithError`, for the same reason as
    /// `BackgroundRemoteAgent.overCapTaskIDs`: URLSession reports our own cancel
    /// as a plain `URLError.cancelled`, byte-identical to a live in-process
    /// cancel — which the converse verdict drops SILENTLY (`.cleanupOnly`: no
    /// bubble, no notification, no Retry). Without this note a peer fabricating
    /// an oversized body made the user's spoken turn vanish off the wrist with
    /// no error anywhere. MAIN-CONFINED.
    private var overCapTaskKeys: Set<TaskKey> = []

    /// Converse tasks whose server-trust challenge the trust delegate refused
    /// because THIS DEVICE DOES NOT TRUST the presented chain. Recorded BEFORE
    /// the disposition is forwarded and consumed by `handleConverseCompletion`,
    /// for the same reason as `overCapTaskKeys`: URLSession reports a cancelled
    /// challenge as a plain `URLError.cancelled`, byte-identical to a live
    /// in-process cancel — which the converse verdict drops SILENTLY
    /// (`.cleanupOnly`: no bubble, no notification, no Retry). Without this note
    /// a pinned gateway whose certificate the watch rejects made the user's
    /// spoken turn vanish off the wrist with the live machine left in
    /// `.uploading`. MAIN-CONFINED — same contract as `responseData` above.
    /// stored WHOLE, never split per verdict: an untrusted chain is fixed on the
    /// server, a key that disagreed under a still-trusted chain is what an
    /// intercepted connection looks like, and a key the watch cannot fingerprint
    /// is neither — the wrist must say which one, and only the full snapshot
    /// carries `pinComparisonUnsupported`. Same registry shape as
    /// `BackgroundRemoteAgent.trustSignalsByTaskID`. MAIN-CONFINED.
    private var trustSignalsByTaskKey: [TaskKey: RemoteAgentTrustEvaluator.AttemptTrustSignals] = [:]

    /// Capture-supersede token per STT task (the
    /// `WatchRecordingService.captureGeneration` captured at enqueue).
    /// Consulted by `handleSTTCompletion` so a cancelled capture's transcript
    /// is dropped instead of chaining the converse hop into a thread the
    /// routing pins no longer describe. In-memory only — a task resurrected
    /// across a launch recovers nil and proceeds (no live machine could have
    /// cancelled it). MAIN-CONFINED — same contract as `responseData` above.
    private var sttTaskGenerations: [TaskKey: Int] = [:]

    /// Continuation-resumers registered by `handleBackgroundEvents(_:)` (the
    /// two `.backgroundTask(.urlSession)` closures in `ConduckWatchApp`).
    /// Resumed only when the matching session has delivered every queued
    /// delegate callback (`urlSessionDidFinishEvents`) AND every persistence
    /// task those callbacks spawned (reply append / STT→converse chain /
    /// failure surfacing) has completed — the OS may suspend or kill the
    /// process the moment the `.backgroundTask` closure returns, so resuming
    /// at didFinishEvents alone would race the store write. Arrays so two
    /// overlapping wakes can't orphan a continuation. MAIN-CONFINED — mirrors
    /// `BackgroundRemoteAgent.drainWaiters`, which queue-confines instead
    /// because that class is explicitly `nonisolated`.
    private var drainWaiters: [BackgroundWake: [() -> Void]] = [:]

    /// Wakes whose `urlSessionDidFinishEvents` has fired; consumed (removed)
    /// when that wake's drain waiters resume. MAIN-CONFINED.
    private var finishedEvents: Set<BackgroundWake> = []

    /// Count of in-flight persistence tasks spawned by delegate callbacks.
    /// Gates the drain waiters. SHARED across both sessions (one counter, not
    /// per-wake): an STT completion chains converse-enqueue work, so holding
    /// either wake until ALL in-flight persistence lands is the conservative
    /// correct gate. MAIN-CONFINED.
    private var pendingPersistenceCount = 0

    /// Resource timeout for the STT background session. Unlike the converse
    /// session's long-compute budget (a self-hosted LLM legitimately thinks
    /// for minutes), an STT upload that hasn't finished in 5 minutes is dead —
    /// the background default (7 DAYS) parked a wedged upload in `.uploading`
    /// with nothing able to exit it. Generous enough for the Bluetooth→
    /// paired-iPhone relay routing and system-deferred transfers while
    /// suspended. Mirrored by the service's live-app `.uploading` watchdog.
    static let sttResourceTimeout: TimeInterval = 300

    lazy var backgroundSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        // Resource timeout only — in background sessions, per-request timeouts
        // are retried internally by the system; the resource clock is the one
        // that reliably terminates a wedged task (delivered as a normal
        // `didCompleteWithError`, routing into the existing failure funnel).
        config.timeoutIntervalForResource = Self.sttResourceTimeout
        // `.main` delegate queue (NOT nil) — `delegateQueue: nil` gave each
        // session its own anonymous serial queue, racing the caller-side
        // `multipartTempFiles`/`responseData` writes (and each other's).
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    /// Background URLSession for the agent converse hop. 300/600 s timeouts
    /// (LOAD-BEARING — self-hosted local-LLM compute on user hardware routinely
    /// takes 1–4 min; the iOS-default 60 s would kill in-flight turns as
    /// "Network Offline" while the gateway is still computing). `sessionSends-
    /// LaunchEvents = true` covers a relaunch when the reply lands after suspend.
    lazy var converseSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.converseSessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        config.timeoutIntervalForRequest = Constants.remoteAgentConverseRequestTimeout
        config.timeoutIntervalForResource = Constants.remoteAgentConverseResourceTimeout
        // `.main` for the same single-queue confinement as `backgroundSession`.
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    private override init() {
        super.init()
    }

    // MARK: - Background-wake drain bridge (mirrors BackgroundRemoteAgent)

    /// SwiftUI `.backgroundTask(.urlSession(...))` entry — call from the App's
    /// modifier closures. Materializes the wake's lazy session (which
    /// re-attaches the system to our delegate, draining pending callbacks) and
    /// then AWAITS until the drain is complete: `urlSessionDidFinishEvents`
    /// has fired for that session AND every persistence task the callbacks
    /// spawned (reply append / converse-task resume / failure surfacing) has
    /// finished. Returning earlier would let the system suspend/kill the
    /// process mid-append and silently lose the turn — the former interim
    /// 4 s grace sleep approximated this window; the waiter replaces it with
    /// the real signal. Mirrors `BackgroundRemoteAgent.handleBackgroundEvents`,
    /// adapted to this class's MainActor confinement (no private queue).
    func handleBackgroundEvents(_ wake: BackgroundWake) async {
        // Touching the lazy session re-creates the URLSession with our
        // delegate, which is what causes pending delegate callbacks to drain.
        switch wake {
        case .stt: _ = backgroundSession
        case .converse: _ = converseSession
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            drainWaiters[wake, default: []].append { continuation.resume() }
            // didFinishEvents may already have fired (the sessions materialize
            // at App.init on a background relaunch, so the system can replay
            // callbacks before this registration runs) — check immediately.
            resumeDrainWaitersIfReady()
        }
    }

    // MARK: - Drain bookkeeping (main-confined)

    /// Mark one persistence task as started. Called from the delegate
    /// callbacks (main) before they spawn their MainActor persistence Task.
    private func beginPersistenceWork() {
        pendingPersistenceCount += 1
    }

    /// Mark one persistence task as finished and resume drain waiters if the
    /// session has also finished delivering events. Called at the end of the
    /// spawned MainActor Tasks (same confinement — no hop needed).
    private func endPersistenceWork() {
        pendingPersistenceCount -= 1
        resumeDrainWaitersIfReady()
    }

    /// Resume a wake's `.backgroundTask` waiters when (a) the system reported
    /// all of that session's queued callbacks delivered and (b) no persistence
    /// task is still running (shared gate — see `pendingPersistenceCount`).
    ///
    /// FLAG LIFECYCLE: a wake's `finishedEvents` membership is consumed
    /// (removed) here on the resume path — see
    /// `BackgroundRemoteAgent.resumeDrainWaitersIfReady` for the full
    /// rationale. RESIDUAL WINDOW (accepted): a didFinishEvents that fires
    /// with no waiter registered for that wake (launch-time session
    /// materialization in `ConduckWatchApp.init` draining leftover events)
    /// leaves the membership armed, so the NEXT wake's waiter resumes early
    /// once — a one-shot regression to pre-await behavior, never a hang; the
    /// persistence counter still gates in-flight writes.
    private func resumeDrainWaitersIfReady() {
        guard pendingPersistenceCount == 0 else { return }
        for wake in Array(finishedEvents) {
            guard let waiters = drainWaiters[wake], !waiters.isEmpty else { continue }
            finishedEvents.remove(wake)
            drainWaiters[wake] = []
            for waiter in waiters { waiter() }
        }
    }

    // MARK: - Upload: STT

    /// Uploads a pre-built `WatchSTTRequest` via background URLSession.
    /// Completion arrives later in the URLSession delegate, which surfaces
    /// the transcript via a local notification (the foreground UI may be
    /// suspended by then).
    ///
    /// Dispatches on `provider.transport`: multipart providers (Mistral /
    /// OpenAI / ElevenLabs) write the multipart body to a temp file;
    /// JSON providers (Gemini / Qwen) write a JSON body to a temp file.
    /// Either way, the body file URL is tracked in `multipartTempFiles`
    /// for cleanup, and the provider ID is JSON-encoded into
    /// `task.taskDescription` (alongside the audio path) via
    /// `STTBackgroundTaskMetadata` so the delegate can route decode dispatch
    /// even after the app process is recycled.
    ///
    /// NOTE on RAM — the tightest memory path on the wrist. JSON-family
    /// providers base64-encode audio inline (~33% inflation), and four copies
    /// are briefly live at once: the audio `Data`, the base64 `String`, the
    /// encoded JSON `Data`, and then the body file. With the 10 MB cap on Qwen
    /// and 14 MB on Gemini, peak working set during body construction is
    /// ~45–50 MB. The body is written straight to disk via
    /// `try data.write(...)`, so the daemon streams it from disk during the
    /// upload itself — only construction is expensive. Re-measure on device
    /// before raising either cap.
    ///
    /// - Parameters:
    ///   - request: provider-shaped payload (audio + language).
    ///   - audioFileURL: original captured audio file on disk. Tracked via
    ///     `task.taskDescription` so the `didCompleteWithError` delegate can
    ///     recover the path and remove the file on success OR failure
    ///     (audio-cleanup mandate).
    ///   - provider: active STT provider (drives endpoint / auth / transport).
    ///   - generation: capture-supersede token
    ///     (`WatchRecordingService.captureGeneration` at enqueue) — lets the
    ///     completion drop a transcript whose capture was cancelled while the
    ///     daemon finished the upload.
    ///   - secrets: Keychain seam, defaulted to the process store — present so
    ///     the two key refusals below (both of which throw before a task is
    ///     created) can be driven in a test without a signed Keychain.
    func uploadSTT(
        request: WatchSTTRequest,
        audioFileURL: URL,
        provider: STTProvider,
        generation: Int,
        secrets: any SecretStore = SettingsDependencies.processDefault.secrets
    ) throws {
        // TYPED key read, for the reason `WatchNetworkClient.uploadSTT` states
        // in full: the slot is written `kSecAttrAccessibleAfterFirstUnlock`, so
        // a rebooted-but-locked watch answers exactly as an empty slot does, and
        // only `errSecItemNotFound` proves absence. `.missing` keeps code 23,
        // whose copy is then true; a blackout raises code 75, which says what
        // actually happened and promises the recording is still there (I3).
        let apiKey: String
        switch WatchIdentityResolver.sttAPIKeyReadResult(forPresetID: provider.id, secrets: secrets) {
        case .present(let key):
            apiKey = key
        case .missing:
            throw AppError.sttMissingAPIKey
        case .unreadable:
            throw AppError.sttKeyUnreadable
        }

        // Effective transcribe URL — fixed per provider. No STT provider
        // carries its model in the URL path any more, so a per-preset override
        // (Feature 1) changes the request BODY and this URL is simply the
        // provider's `transcribeURL`. The Watch never reaches the BYO
        // `customOpenAICompat` provider on this path (its audio is relayed to
        // iPhone), so the dynamic-base-URL resolution stays iPhone-only.
        var urlRequest = URLRequest(url: provider.transcribeURL)
        urlRequest.httpMethod = "POST"
        provider.auth.apply(to: &urlRequest, apiKey: apiKey)

        let bodyFileURL: URL
        switch provider.transport {
        case .multipart:
            let boundary = UUID().uuidString
            urlRequest.setValue(
                "multipart/form-data; boundary=\(boundary)",
                forHTTPHeaderField: "Content-Type"
            )
            bodyFileURL = try request.writeToFile(boundary: boundary)
        case .json:
            guard let factory = provider.jsonBodyFactory else {
                throw AppError.sttDecodingFailure
            }
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            bodyFileURL = try writeBackgroundJSONBody(
                factory: factory,
                audioData: request.audioData,
                language: request.language,
                model: request.model
            )
        case .inProcess:
            // `.inProcess` is unreachable on the Watch target
            // by construction — Apple `SpeechAnalyzer` isn't available
            // on watchOS, and Apple-active Watch recordings are routed
            // through `AppleSpeechRelayCoordinator` (file
            // relay to iPhone) before this uploader is ever consulted.
            // Defensive throw covers any race where the
            // envelope flips to Apple between recording start and
            // upload dispatch.
            throw AppError.sttProviderUnreachable
        }

        let task = backgroundSession.uploadTask(with: urlRequest, fromFile: bodyFileURL)
        // Cleanup hand-off: the audio path AND provider ID travel with
        // the task. JSON-encoded `STTBackgroundTaskMetadata` survives cross-
        // launch via `taskDescription` (the URLSession daemon preserves it
        // across app process recycles).
        // `bodyPath` rides the envelope alongside `audioPath`, byte-for-byte the
        // shape `handleConverseCompletion` already relies on
        // (`RemoteAgentBackgroundMetadata.bodyPath`). LOAD-BEARING: the body file
        // holds a complete second copy of the recording (raw bytes for multipart,
        // base64 for JSON), it was tracked ONLY in `multipartTempFiles`, and that
        // registry dies with the process — while suspend+relaunch is the DESIGNED
        // path for a wrist background upload. Every cross-launch completion
        // therefore orphaned one voice recording in `temporaryDirectory`, against
        // the never-persist-audio invariant this file's own cleanup mandate
        // asserts.
        let metadata = STTBackgroundTaskMetadata(
            audioPath: audioFileURL.path,
            providerID: provider.id,
            bodyPath: bodyFileURL.path
        )
        do {
            task.taskDescription = try metadata.encodedString()
        } catch {
            // Couldn't encode metadata — fall back to bare audio path so the
            // delegate can still clean up the audio file (provider lookup
            // will use the default in `STTProvider.lookup(id:)`).
            task.taskDescription = audioFileURL.path
        }
        let key = TaskKey(wake: .stt, id: task.taskIdentifier)
        multipartTempFiles[key] = bodyFileURL
        sttTaskGenerations[key] = generation
        task.resume()

        WatchLog.note(.stt, "stt.bg.start", ["task": task.taskIdentifier, "provider": provider.id])
    }

    /// Write a JSON-family request body to a temp file for background
    /// URLSession streaming. Mirrors `STTMultipartBuilder.writeBodyFile` for
    /// the multipart family; caller cleans up the returned URL via the
    /// `multipartTempFiles` registry.
    private func writeBackgroundJSONBody(
        factory: STTJSONBodyFactory.Type,
        audioData: Data,
        language: String?,
        model: String
    ) throws -> URL {
        let bodyData = try factory.buildRequestBody(audioData: audioData, language: language, model: model)
        let bodyFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stt-json-body-\(UUID().uuidString).json")
        try bodyData.write(to: bodyFileURL)
        return bodyFileURL
    }

    // MARK: - Upload: Converse (agent hop)

    /// The per-dispatch output folder a WRIST turn names on the wire, or nil for
    /// "this turn invites nothing back".
    ///
    /// THE WRIST NAMES A FOLDER TOO, and that is the point: naming a path costs
    /// nothing — no credential, no capability, no round trip — so the one device
    /// that deliberately never receives the file-server credential is not the one
    /// device whose turns can never return a file. An iPhone/iPad/Mac lists the
    /// folder later.
    ///
    /// GATED ON THE LANE IDENTITY, never on readiness alone.
    /// `WatchSettingsReader.remoteAgentFileLane` documents `ready == true` with
    /// `laneID == nil` as legitimate and means one thing: the paired iPhone
    /// predates the lane courier. In exactly that state the store DROPS the
    /// folder — `ConversationStore.appendMessage` persists `outputBoxKey` only
    /// alongside an `outputScanLaneID`, deliberately, because a folder with no
    /// owning lane could never be listed against a provable server. Minting on
    /// readiness alone therefore puts a path on the wire that nothing will ever
    /// read, and an agent that obeys writes files into a directory unreachable by
    /// any route — strictly worse than never having asked. The pair appears and
    /// disappears together, here as everywhere else.
    ///
    /// NO ABSENCE ASSERTION, unlike every credentialled surface. The wrist cannot
    /// make one and does not need to: freshness rests on `OutboxKey`'s entropy,
    /// and the device that eventually READS the folder is the one that can tell a
    /// real listing from a catch-all server.
    ///
    /// GATED ON THE RETURN CAPABILITY TOO, and it is a gate, not a nuance. A
    /// server that answers `405`/`501` to a `PROPFIND` can never list this folder,
    /// so naming one on that lane invites the agent to write into a directory
    /// nothing can ever read — and a capable device that later opens the thread
    /// runs the retroactive scan, fails, and shows a permanent "couldn't read your
    /// file server" fault for a limitation Settings already states plainly, in
    /// amber, as "Uploads only". The wrist cannot discover this for itself (it
    /// holds no file-server credential by design and issues no absence witness),
    /// so the iPhone — which can, and did — couriers the answer on
    /// `RemoteAgentBroadcastEnvelope.fileTransferReturnCapable`; the wrist caches
    /// it per ref and hands it back through `remoteAgentFileLane(for:)`. An
    /// un-upgraded iPhone omits the key, it decodes and defaults to `true`, and
    /// this surface keeps its pre-courier behaviour rather than losing file return
    /// for want of a key nobody wrote.
    ///
    /// Gating on the LANE ID instead is not a substitute and must not be tried:
    /// the id is also what `ConversationHistoryAssembler` uses to recognise a
    /// thread's earlier server files as reachable, and an upload-only lane's
    /// earlier files ARE reachable — withholding it would make every wrist turn
    /// claim the user's own uploads are unavailable.
    ///
    /// NOTHING IS SAID when the refusal is the capability, matching what the
    /// iPhone's own mint does with `OutboxMintOutcome.laneCannotReturn`: a
    /// permanent property of the user's server is a limitation they can read in
    /// Settings, and a per-turn complaint about it is the definition of noise.
    /// The turn still goes out, still carries the spoken clause, and still uploads
    /// attachments — only the invitation to send something back is withheld.
    ///
    /// Takes the resolver's whole verdict rather than a bare id so every half
    /// stays visible at the decision: `ready == false` must mint nothing even if
    /// an identity is somehow in hand, which is the same fail-closed rule the
    /// resolver already applies one layer down.
    nonisolated static func outboxKey(
        forLane lane: (ready: Bool, laneID: String?, returnCapable: Bool),
        conversationID: UUID
    ) -> String? {
        guard lane.ready, lane.laneID != nil, lane.returnCapable else { return nil }
        return OutboxKey.mint(conversationID: conversationID)
    }

    /// Issue the agent converse turn over a single chosen session
    /// (`POST /v1/chat/completions`). The user turn is expected to ALREADY be
    /// appended to the store by the caller (so the store is authoritative even
    /// if the reply never lands); this builds the request body, writes it to a
    /// tmp file, stamps `RemoteAgentBackgroundMetadata` onto `taskDescription`
    /// (body path + conversationID + backend, for cross-launch recovery), and
    /// starts the upload. The default is durable background delivery.
    /// Foreground streaming is opt-in and never retries on wrist drop.
    ///
    /// Client-owned history: a STATELESS request carrying the FULL trimmed
    /// `messages[]`. No session header, no `conversation` field, no 423/lock path.
    ///
    /// Cleanup: the body tmp file is tracked in `multipartTempFiles` and
    /// removed in the single `defer` of `didCompleteWithError` on every path.
    ///
    /// `stampsActiveConversation` is the resolver's stamping verdict (no
    /// default — single call site, the caller must decide): true for IMPLICIT
    /// (headless / Ask / minted) turns, false for the pinned in-thread
    /// composer, which must not retarget the per-device quick-capture pointer.
    /// Rides `RemoteAgentBackgroundMetadata` so the reply-time stamp survives
    /// a cross-launch process recycle.
    ///
    /// `userMessageID` is the `Message.id` of the user turn the caller just
    /// appended. It rides the same metadata envelope so the completion handler
    /// can flip THAT EXACT turn (`sent` / `failed`) after a cross-launch process
    /// recycle. Not optional: the one call site always knows it, and the
    /// conversation-wide fallback below exists only for tasks enqueued before
    /// the wrist threaded an id at all.
    ///
    /// `inputMode` is how the user PRODUCED this turn — dictated or typed. Only
    /// the recording service knows (both modes funnel through this one
    /// uploader), so it is a required parameter rather than a wrist-side guess.
    /// It is measurement provenance for the gateway-attempt ledger and reaches
    /// nothing on the wire.
    ///
    /// ASYNC because the attempt row is opened INSIDE, at the last boundary
    /// before `resume()`. Opening it earlier would record dispatches that never
    /// happened (a body write that throws, a metadata encode that fails); the
    /// caller is already in an async context, so the await costs it nothing.
    ///
    /// - Throws: `AppError.remoteAgentNotConfigured` if URL/token absent;
    ///   `.remoteAgentInvalidResponse` if metadata/body encoding fails.
    func uploadConverse(
        ref: String,
        url: URL,
        token: String,
        authScheme: RemoteAgentAuthScheme = .bearer,
        model: String?,
        priorTurns: [ConverseRequest.Message],
        // The assembler's count of what those prior turns carry inline on THIS
        // request (images, extracted text-file blocks), for the ledger's
        // attachment measurement. A dispatch-time fact the uploader cannot
        // recompute — a spliced text block is indistinguishable from ordinary
        // text once assembled. Nil (a caller that predates the shape) records
        // the pair as zero rather than failing the send: measurement never
        // blocks a turn.
        priorTurnShape: ConverseRequest.PriorTurnShape? = nil,
        newUserText: String,
        conversationID: UUID,
        userMessageID: UUID,
        inputMode: GatewayInputMode,
        stampsActiveConversation: Bool,
        stream: WatchReplyStream? = nil,
        coordinatorGate: (@MainActor () async -> Bool)? = nil
    ) async throws {
        await ProSubscriptionStore.shared.awaitInitialAccess()
        guard await coordinatorGate?() != false else { throw AppError.remoteAgentNotConfigured }
        if let stream, stream.cancelled {
            await ConversationStore.shared.markPendingUserTurn(messageID: userMessageID, to: "failed")
            stream.endRecovery()
            return
        }
        guard WatchSettingsReader.shared.isRemoteAgentActive(ref) else {
            throw AppError.invalidRequest(message: GatewayActivationState.inactiveMessage)
        }
        let endpoint = url.appending(path: "v1/chat/completions")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = Constants.remoteAgentConverseRequestTimeout
        // `.bearer` sets the header; `.none` (keyless) omits it.
        authScheme.apply(to: &request, token: token)
        request.setValue(stream == nil ? "application/json" : "text/event-stream, application/json",
                         forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // The Watch is a SPOKEN surface — the reply is heard aloud / glanced on
        // the wrist — so hardcode `surface: .spoken` HERE (both dictated and
        // typed sends funnel through this one uploader; the clause's wording
        // covers a glanced-or-heard compact surface either way), keeping the
        // spoken clause out of every watch view file. The wrist can't evaluate
        // file-lane readiness itself (the credential never syncs to it), so it
        // reads the iPhone-couriered per-ref value; a lane that also couriered
        // its identity splices the outbox location first (location → spoken).
        // Readiness, lane identity AND return capability in ONE resolve, because
        // they are one decision — see `outboxKey(forLane:conversationID:)`.
        // `fileServerReady` stays the READINESS half alone on purpose: an
        // upload-only lane can still take files, so the turn keeps its delivery
        // clause and loses only the outbox location, which is exactly the shape
        // the iPhone/CarPlay dispatch produces for the same server.
        // The identity is captured
        // HERE, at dispatch, and carried on the task — it is a dispatch-time fact
        // that cannot be reconstructed when the reply lands (a wrist turn can run
        // for minutes, and the user can repoint the file server on the iPhone
        // meanwhile). Re-reading at landing would credit the reply to whatever
        // lane happens to be current, which is the one genuinely unsafe move
        // available here.
        let fileLane = WatchSettingsReader.shared.remoteAgentFileLane(for: ref)
        let fileServerReady = fileLane.ready

        let outboxKey = Self.outboxKey(forLane: fileLane, conversationID: conversationID)

        // The selected model travels with hosted and custom requests.
        let body = ConverseRequest(
            messages: RemoteAgentClient.assembleMessages(
                priorTurns: priorTurns,
                newUserText: newUserText,
                fileServerReady: fileServerReady,
                outboxKey: outboxKey,
                surface: .spoken
            ),
            stream: stream != nil,
            model: model,
            gateway: RemoteAgentRef(rawString: ref)
        )
        let bodyData = try JSONEncoder().encode(body)

        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("conduck-watch-converse-body-\(UUID().uuidString).json")
        try bodyData.write(to: bodyURL, options: [.atomic])

        // ONE dispatch mints ONE candidate attempt id and ONE deterministic
        // reply id, both HERE, so they can be pre-encoded into the durable task
        // metadata before anything is stored. The reply id is what makes the
        // landing idempotent across the process recycle this lane is built
        // around — a relaunched delegate replaying a completion probes for the
        // reply it would have written instead of writing a second one — and it
        // owes nothing to the ledger, which is fail-open and may store nothing
        // at all.
        let attemptID = UUID()
        let agentMessageID = stream?.messageID ?? UUID()

        func metadataEnvelope(attemptID: UUID?) -> RemoteAgentBackgroundMetadata {
            RemoteAgentBackgroundMetadata(
                bodyPath: bodyURL.path,
                conversationID: conversationID.uuidString,
                backendRawValue: ref,
                // Rides the task so the completion handler can address THIS turn
                // rather than every `sending` turn in the conversation.
                userMessageID: userMessageID,
                stampsActiveConversation: stampsActiveConversation,
                // Rides the task so the identity survives suspension, a cross-launch
                // process recycle, and any settings edit between now and the reply.
                // Nil (no ready lane, or a pre-courier iPhone) → the reply lands
                // unstamped, exactly as before: no scan, but also no wrong scan.
                fileTransferLaneID: fileLane.laneID,
                // The folder named on the wire above. The wrist never reads it —
                // it records where the request invited files so a capable device
                // can, and carrying it on the task is what survives a wrist-drop,
                // a suspension, or a cross-launch process recycle. Non-nil only
                // where `fileTransferLaneID` is (see `outboxKey(forLane:…)`), so the
                // pair the store insists on lands whole or not at all.
                outputBoxKey: outboxKey,
                // Nil in the fallback variant, which is what a dispatch whose
                // measurement never opened must carry: an absent id lands the
                // turn exactly as a pre-upgrade blob does and fabricates no row
                // after the fact.
                attemptID: attemptID,
                agentMessageID: agentMessageID
            )
        }

        // BOTH variants are encoded BEFORE the row is opened, because the id may
        // only be recorded if it can actually ride the task. The attempt-free
        // variant is the one that must encode — its failure is the pre-existing
        // hard abort — while a failure of the attempt-bearing variant only costs
        // this dispatch its measurement, which is the fail-open direction.
        let attemptFreeString: String
        do {
            attemptFreeString = try metadataEnvelope(attemptID: nil).encodedString()
        } catch {
            try? FileManager.default.removeItem(at: bodyURL)
            throw AppError.remoteAgentInvalidResponse
        }
        let attemptBearingString = try? metadataEnvelope(attemptID: attemptID).encodedString()

        // The final pre-transport boundary. Nil back (store unavailable, insert
        // refused) means this dispatch simply goes unmeasured — a valid
        // BYO-gateway turn is never failed in order to count it.
        //
        // The live stream doubles as the pending-dispatch cancellation
        // token. Check it again after this await, before any POST.
        var attemptContext: GatewayAttemptContext? = nil
        if attemptBearingString != nil {
            attemptContext = await ConversationStore.shared.beginGatewayAttempt(
                draft: GatewayAttemptDraft(
                    attemptID: attemptID,
                    conversationID: conversationID,
                    userMessageID: userMessageID,
                    // The configured SLOT, never the endpoint behind it — the
                    // `ref` parameter IS `RemoteAgentRef.rawString` (the caller
                    // parses it with `RemoteAgentRef(rawString:)`).
                    gatewayRef: ref,
                    origin: .watch,
                    inputMode: inputMode,
                    // The exact value sent; nil where the request omitted `model`
                    // and the gateway's own default answered.
                    requestedModel: model,
                    // Literal, because `SourceDevice` is a main-target type the
                    // Watch cannot see — and the wrist is the only device this
                    // uploader ever runs on, so there is nothing to derive.
                    deviceClass: "watch",
                    // Structurally zero: the wrist composes text and dictation
                    // only, with no attachment affordance. Explicit 0 (not nil) —
                    // this row IS measured, and it measured none.
                    currentTurnInlineImageCount: 0,
                    priorTurnInlineImageCount: priorTurnShape?.inlineImageCount ?? 0,
                    currentTurnInlineTextFileCount: 0,
                    priorTurnInlineTextFileCount: priorTurnShape?.inlineTextFileCount ?? 0
                )
            )
        }

        // Nothing fallible may run between a successful open and `resume()`, or
        // a row would be left open for a task that was never started.
        let metadataString: String
        if attemptContext != nil, let attemptBearingString {
            metadataString = attemptBearingString
        } else {
            metadataString = attemptFreeString
        }

        // The attempt write suspends. Recheck the task's tail as well as
        // paired settings and cancellation. The caller owns the failed
        // user-turn transition if anything changed before POST.
        let reviewExpired = await coordinatorGate?() == false
        if stream?.cancelled == true || reviewExpired {
            try? FileManager.default.removeItem(at: bodyURL)
            if !reviewExpired {
                await ConversationStore.shared.markPendingUserTurn(messageID: userMessageID, to: "failed")
            }
            if attemptContext != nil,
               let cancelled = Self.terminalObservation(
                   for: .cleanupOnly, attemptID: attemptID, completedAt: Date(), reported: nil
               ) {
                await ConversationStore.shared.terminalizeGatewayAttempt(cancelled)
            }
            if reviewExpired { throw AppError.remoteAgentNotConfigured }
            stream?.endRecovery()
            return
        }
        let session = stream == nil ? converseSession : makeLiveSession()
        let task = session.uploadTask(with: request, fromFile: bodyURL)
        task.taskDescription = metadataString
        let key = key(for: session, task: task)
        streams[key] = stream
        stream?.attach(task)
        multipartTempFiles[key] = bodyURL
        task.resume()

        WatchLog.note(.converse, "converse.bg.start", ["task": task.taskIdentifier])
    }

    /// Every conversation this wrist still has a live background task for,
    /// across BOTH sessions. Read from `allTasks` rather than an in-memory
    /// registry for the case this exists to serve: after the relaunch that
    /// stranded the turn, the registry is empty and the tasks are not.
    ///
    /// An STT task contributes nothing — its `taskDescription` carries
    /// `STTBackgroundTaskMetadata`, which has no conversation id and does not
    /// decode as a converse envelope — and that is correct rather than a gap:
    /// the wrist appends its user turn only once the transcript is in hand, so
    /// an in-flight STT hop has no `sending` row to protect yet.
    func liveConversationIDs() async -> Set<UUID> {
        var live = Set(streams.values.map(\.conversationID))
        for session in [converseSession, backgroundSession] {
            for task in await session.allTasks {
                guard let id = task.taskDescription
                    .flatMap({ try? RemoteAgentBackgroundMetadata.decode($0) })
                    .flatMap({ UUID(uuidString: $0.conversationID) }) else { continue }
                live.insert(id)
            }
        }
        return live
    }

    // MARK: - URLSessionDataDelegate

    /// Shared by BOTH sessions (STT + converse) — hence the session-derived
    /// `TaskKey`. Accumulation is BOUNDED by
    /// `Constants.maxBackgroundResponseBytes`: the body is peer-controlled and was
    /// appended with no ceiling, and the wrist is the tightest memory budget of
    /// any surface — so a fabricated multi-MB answer jetsams here first. Over the
    /// ceiling the task is cancelled and the partial buffer dropped (it can never
    /// decode), and the key is noted in `overCapTaskKeys` BEFORE `cancel()` so
    /// `didCompleteWithError` can tell OUR cancel from a live in-process one.
    /// Same shape as `BackgroundRemoteAgent` / `CarPlayConverseUploader` /
    /// `STTClient+Background`; the wrist carries its verdict through the pure
    /// `WatchConverseCompletionVerdict` rather than a per-lane branch.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let key = key(for: session, task: dataTask)
        // Already over cap and cancelled — drop straggler chunks the daemon had
        // already queued (re-accumulating them would defeat the cap).
        guard !overCapTaskKeys.contains(key) else { return }
        if let stream = streams[key], let response = dataTask.response,
           ConverseEventStream.accepts(response) {
            if stream.receive(data) { dataTask.cancel() }
            return
        }
        // Some servers honor this same request by returning a single JSON
        // response. Keep it and non-2xx bodies on the ordinary decode path.
        let buffered = responseData[key]?.count ?? 0
        guard buffered + data.count <= Constants.maxBackgroundResponseBytes else {
            overCapTaskKeys.insert(key)
            responseData[key] = Data()
            dataTask.cancel()
            return
        }
        // Subscript-with-default `_modify` appends in place. Copying the value out
        // and back (the previous shape) re-allocated the whole buffer per chunk,
        // making a large body quadratic in its own size.
        responseData[key, default: Data()].append(data)
    }

    /// Only foreground sessions can veto redirects. Never let a redirect
    /// take conversation history or credentials to a new origin.
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let source = response.url, let target = request.url,
              RemoteAgentTrustEvaluator.sameOrigin(source, target),
              EndpointURLPolicy.isAdmissible(target) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    /// TASK-level server-trust challenge handler. The converse session applies
    /// the gateway's stored SPKI fingerprint as an optional pin ON TOP OF system
    /// trust (see `RemoteAgentTrustEvaluator`) — it can only tighten, never
    /// rescue, an untrusted chain; the STT session uses default ATS handling
    /// (Mistral/etc. carry publicly-trusted certs).
    ///
    /// TASK-level, not session-level, because the per-task notes below need a
    /// task identity to key on — and for a server-trust challenge a session-level
    /// handler takes precedence over this one, so exactly one of the two may
    /// exist. Same shape as `CarPlayConverseUploader` / `BackgroundRemoteAgent` /
    /// `STTClient+Background`, which all implement only this variant. Both
    /// sessions route through it; the STT session takes the plain
    /// default-handling arm.
    ///
    /// Build the evaluator HERE, reading the CURRENT
    /// fingerprint, rather than once in a property initializer. At a cold
    /// ControlWidget launch the in-memory fingerprint was nil until the durable
    /// stores hydrated it (`WatchSettingsReader`); a once-built evaluator would
    /// have captured that nil and failed to apply a pin the user had already
    /// typed in. A fresh read per challenge always sees the hydrated value (and
    /// any rotation).
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard session !== backgroundSession,
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // The converse session is shared across backends, so resolve the pin for
        // THIS TASK's gateway (not a single global fingerprint), letting
        // concurrent in-flight turns to different gateways each apply their own
        // pin on top of system trust. The ref comes from the task's own
        // `taskDescription` envelope, stamped at enqueue and durable across a
        // relaunch — the Watch carries its ref rawString in `backendRawValue`,
        // the same value that chose the URL and token, so the pin can never
        // belong to a different gateway than the request.
        //
        // HOST-BLIND, deliberately, matching every sibling background lane
        // (`RemoteAgentTrustEvaluator.converseTaskPin(for:metadata:)`,
        // `STTClient+Background`, `BackgroundFileTransfer`). A background
        // `URLSession` always follows redirects and never delivers
        // `willPerformHTTPRedirection` (SDK contract), so this callback is the
        // ONLY place the wrist can push back on a cross-host hop. Resolving by
        // CHALLENGE HOST instead returned nil for a redirect target and degraded
        // exactly that hop to default ATS — the pin stopped applying precisely
        // where it mattered, letting a compromised gateway replay the request
        // body (the conversation history and the bearer header) to any host
        // holding an ordinary publicly-trusted certificate. Host-blind, that
        // target must present the PINNED KEY or the evaluator cancels.
        //
        // HONEST LIMIT — a mitigation, not a redirect veto, identical to the one
        // documented on `converseTaskPin`: a pin compare proves "same key", not
        // "same origin". Point the wrist's gateway at the TERMINAL URL.
        let key = key(for: session, task: task)
        let fingerprint: String?
        if let stream = streams[key] {
            // A streaming session lives in this process only. Freeze its
            // pin beside the endpoint and auth, so a later settings pull
            // cannot relax the in-flight task's trust policy.
            fingerprint = stream.fingerprint
        } else {
            fingerprint = task.taskDescription
                .flatMap { try? RemoteAgentBackgroundMetadata.decode($0) }
                .map(\.backendRawValue)
                .flatMap { WatchSettingsReader.shared.remoteAgentCertFingerprint(forRef: $0) }
        }

        // No pin → default ATS, and NO note recorded. The evaluator's
        // `SecTrustEvaluateWithError` call inside a challenge is ADVISORY: it
        // also fails when evaluation could not complete (an OCSP/CRL fetch that
        // needed the network, say), and on the unpinned path it does not cancel,
        // so the system may go on to accept the chain and the request succeed.
        // A note recorded there would therefore be free to mislabel an ordinary
        // later failure — including a genuine user cancel — as a certificate
        // problem. With a pin the evaluator CANCELS a rejected chain, so a note
        // can only ever describe a connection that was actually refused. The
        // unpinned untrusted case is surfaced instead by the certificate arm in
        // `WatchNetworkFailureCopy`, which keys on the codes where the SYSTEM
        // named the certificate.
        guard let fingerprint, !fingerprint.isEmpty else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let evaluator = RemoteAgentTrustEvaluator(pinnedFingerprintHex: fingerprint)
        evaluator.urlSession(session, didReceive: challenge) { disposition, credential in
            // Record the evaluator's OWN verdicts rather than inferring from the
            // disposition: a cancel here means "this device does not trust the
            // chain", "the pinned key did not match", or "the key cannot be
            // fingerprinted at all", and the three must not be collapsed. Noted BEFORE the handler is forwarded, because
            // URLSession afterwards reports plain `.cancelled` — indistinguishable
            // from a user cancel, which the verdict drops silently. The evaluator
            // invokes this handler synchronously on the session's `.main` delegate
            // queue, which is this class's confinement contract, so the writes
            // land on the same serial queue as every other registry here.
            let signals = evaluator.attemptSignals
            if signals != .empty {
                MainActor.assumeIsolated { self.trustSignalsByTaskKey[key] = signals }
            }
            completionHandler(disposition, credential)
        }
    }

    /// System signal that every queued delegate callback for `session` has
    /// been delivered. Flags the matching wake and resumes its
    /// `.backgroundTask` waiters once the spawned persistence work has also
    /// drained. Delivered on `OperationQueue.main` like every callback here.
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        finishedEvents.insert(session === converseSession ? .converse : .stt)
        resumeDrainWaitersIfReady()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Route by session identity: converse vs STT have separate completion
        // paths (different metadata envelope, different persistence + UX).
        if session !== backgroundSession {
            handleConverseCompletion(task: task, key: key(for: session, task: task), error: error)
            if session !== converseSession { session.finishTasksAndInvalidate() }
            return
        }

        let key = TaskKey(wake: .stt, id: task.taskIdentifier)

        // Capture-supersede token registered at enqueue. Nil for a task
        // resurrected across a launch — the registry died with the process,
        // and nothing live could have cancelled that capture, so it proceeds.
        let generation = sttTaskGenerations.removeValue(forKey: key)

        // Consume OUR over-cap note (recorded in `didReceive data:` before the
        // cancel). Read here, not in the `defer`, because the transport branch
        // below returns before it runs — and removed on EVERY path so the set
        // cannot grow across dropped tasks.
        let responseOverCap = overCapTaskKeys.remove(key) != nil

        // Recover provider context + audio path from `taskDescription`. JSON-
        // encoded `STTBackgroundTaskMetadata` is the canonical form; the
        // raw-path fallback is the encoding-failure escape hatch from
        // `uploadSTT` (still lets us clean up the audio file even if we
        // can't recover the provider — falls back to `mistralVoxtral`).
        let (audioPath, bodyPath, provider): (String?, String?, STTProvider) = {
            guard let desc = task.taskDescription, !desc.isEmpty else {
                return (nil, nil, .mistralVoxtral)
            }
            if let meta = try? STTBackgroundTaskMetadata.decode(desc) {
                return (meta.audioPath, meta.bodyPath, STTProvider.lookup(id: meta.providerID))
            }
            // Legacy / fallback: raw audio path with no provider info.
            return (desc, nil, .mistralVoxtral)
        }()

        // AUDIO-CLEANUP MANDATE: BOTH temp files (audio + body) are removed
        // in a single `defer`, on success OR failure. A thrown decode error
        // inside `handleSTTCompletion` cannot bypass this. The body is pulled
        // from the tracked registry AND from the envelope's `bodyPath` — the same
        // belt-and-braces `handleConverseCompletion` uses below, and required for
        // the same reason: the registry dies with the process, and this task is
        // EXPECTED to complete after a suspend+relaunch, so the registry-only
        // version left a full copy of the recording orphaned in tmp.
        defer {
            responseData.removeValue(forKey: key)
            if let bodyURL = multipartTempFiles.removeValue(forKey: key) {
                try? FileManager.default.removeItem(at: bodyURL)
            }
            if let bodyPath, !bodyPath.isEmpty {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: bodyPath))
            }
            if let audioPath, !audioPath.isEmpty {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: audioPath))
            }
        }

        // Cancel-supersede gate for EVERY outcome of this task — failure
        // branches included: a cancelled capture's late transport error /
        // empty response / HTTP failure must not post a failure notification
        // or take over the machine (which may already be running a NEWER
        // turn — `handleBackgroundFailure`'s nil-conversationID takeover
        // can't disambiguate). Cleanup is owned by the `defer` above either
        // way. Same `.main`-delegate-queue `assumeIsolated` contract as
        // `handleSTTCompletion`.
        if let generation,
           generation != MainActor.assumeIsolated({ WatchRecordingService.shared.captureGeneration }) {
            WatchLog.note(.stt, "stt.bg.dropped", ["reason": "superseded", "provider": provider.id])
            return
        }

        if let error {
            // OUR over-cap cancel — a transcript body past
            // `Constants.maxBackgroundResponseBytes`, i.e. a provider fabricating
            // a response, NOT a connectivity problem. Surfaced as the plain
            // could-not-process copy (mirrors the iPhone lane's `.invalidResponse`)
            // instead of the honest-but-wrong "check your connection" wording.
            if responseOverCap {
                WatchLog.error(.stt, "stt.bg.overcap")
                surfaceTurnFailure(
                    message: String(localized: "Could not process response.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                    conversationID: nil
                )
                return
            }
            WatchLog.error(.stt, "stt.bg.transport", ["domain": (error as NSError).domain, "code": (error as NSError).code])
            // The same companion-routing trap can sink a direct cloud-STT upload;
            // honest connectivity copy, generic fallback otherwise. STT tasks carry
            // no conversation binding → nil (the funnel still unsticks a live
            // `.uploading` machine).
            surfaceTurnFailure(
                message: WatchNetworkFailureCopy.transportFailureMessage(
                    for: error,
                    fallback: String(localized: "Recording could not be sent. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                ),
                conversationID: nil
            )
            return
        }

        // Status map FIRST, with whatever body arrived (possibly none). An
        // HTTP error can carry an empty body — a bare 429 is the common case —
        // and `responseData[key]` only exists once a data chunk lands. Gating
        // the map behind a body-present check would report "No response
        // received" for a rate limit the map classifies deliberately, and the
        // map is written to degrade to its status-only verdict on a nil body.
        let body = responseData[key]
        if let http = task.response as? HTTPURLResponse,
           let mapped = provider.statusMap.map(http.statusCode, body) {
            WatchLog.error(.stt, "stt.bg.http", ["provider": provider.id, "status": http.statusCode, "code": mapped.errorCode])
            // xcstrings
            surfaceTurnFailure(
                message: String(localized: "Recording could not be sent. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                conversationID: nil
            )
            return
        }

        // 2xx from here — decoding genuinely needs a body.
        guard let data = body else {
            // xcstrings
            surfaceTurnFailure(
                message: String(localized: "No response received from server.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                conversationID: nil
            )
            return
        }

        handleSTTCompletion(data: data, provider: provider, generation: generation)
    }

    // MARK: - Completion Handler

    private func handleSTTCompletion(data: Data, provider: STTProvider, generation: Int?) {
        // Cancel-supersede gate (mirrors `runSTTUpload`'s): the user cancelled
        // this capture while the daemon finished the upload — drop the
        // transcript instead of chaining the converse hop into a thread the
        // routing pins no longer describe. File cleanup is owned by the
        // delegate's `defer` either way. `captureGeneration` is MainActor
        // state; this method runs on the sessions' `.main` delegate queue (the
        // class's confinement contract), so `assumeIsolated` reads it without
        // an async hop — and traps loudly if that contract is ever broken.
        if let generation,
           generation != MainActor.assumeIsolated({ WatchRecordingService.shared.captureGeneration }) {
            WatchLog.note(.stt, "stt.bg.dropped", ["reason": "superseded", "provider": provider.id])
            return
        }
        do {
            let response: STTResponse
            switch provider.transport {
            case .multipart:
                guard let shape = provider.responseShape else {
                    throw AppError.sttDecodingFailure
                }
                response = try STTResponseDecoder.decode(data, shape: shape)
            case .json:
                guard let factory = provider.jsonBodyFactory else {
                    throw AppError.sttDecodingFailure
                }
                response = try factory.decodeResponse(data)
            case .inProcess:
                // Unreachable — `.inProcess` providers never
                // produce a background-URLSession response on the Watch
                // (no network round-trip). The dispatch side rejects
                // these earlier; this arm covers the exhaustiveness
                // requirement only.
                throw AppError.sttDecodingFailure
            }
            let text = response.text

            // Privacy: never log the transcript itself.
            WatchLog.note(.stt, "stt.bg.decoded", ["provider": provider.id, "chars": text.count])

            // STT succeeded in the background. Chain the agent hop instead
            // of surfacing the bare transcript — the Watch is a conversational
            // surface. `startConverseHop` resolves/creates the conversation,
            // appends the user turn, and starts the background converse upload;
            // the converse delegate then appends the agent reply + notifies.
            // (The foreground state machine may already be torn down; the hop is
            // store-backed and notification-driven either way.)
            // Counted as persistence work so the STT wake's `.backgroundTask`
            // closure holds open through user-turn append + converse-task
            // resume — once the converse task is resumed it survives
            // suspension (owned by the system daemon).
            beginPersistenceWork()
            Task { @MainActor in
                await WatchRecordingService.shared.startConverseHop(transcript: text)
                endPersistenceWork()
            }
        } catch {
            // Surface the actual error's message — a 200-empty now decodes to
            // `.noSpeechDetected` ("Didn't catch any speech…") rather than a
            // generic "Could not process response." Covers the suspend→relaunch
            // background path. Privacy: log the stable error code, never content.
            let appError = error as? AppError
            WatchLog.error(.stt, "stt.bg.decode", ["code": appError?.errorCode ?? -1])
            surfaceTurnFailure(
                message: appError?.errorDescription
                    ?? String(localized: "Could not process response.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                conversationID: nil
            )
        }
    }

    // MARK: - Completion Handler: Converse (agent hop)

    /// Converse-session completion. Mirrors the iOS `BackgroundRemoteAgent`
    /// shape: decode `choices[0].message.content`, append the AGENT reply to the
    /// `ConversationStore`, bump the active-conversation pointer (IMPLICIT
    /// turns only, per the metadata's `stampsActiveConversation` verdict),
    /// post a local reply notification + `.success` haptic, and report
    /// the last-successful-turn timestamp to iPhone on success.
    ///
    /// Cleanup: a single `defer` removes the body tmp file on EVERY path
    /// (success / failure / cancel). No 423 / no lock-retry — client-owned
    /// history pins no server session (that case is retired).
    private func handleConverseCompletion(task: URLSessionTask, key: TaskKey, error: Error?) {
        // FIRST statement in the callback, before any decode, fetch or store
        // hop: this is the instant the hop ended, and the elapsed time it closes
        // has to measure the gateway, not the persistence that follows it.
        let completedAt = Date()
        let stream = streams.removeValue(forKey: key)

        // Recover the metadata envelope (body path + conversationID + backend)
        // from `taskDescription` — survives a cross-launch process recycle.
        let metadata: RemoteAgentBackgroundMetadata? = task.taskDescription.flatMap {
            try? RemoteAgentBackgroundMetadata.decode($0)
        }

        // Cleanup mandate (load-bearing): delete the request-body temp
        // file on EVERY exit path — success, failure, OR cancel. Pull both the
        // tracked-registry URL and the metadata path so cleanup works even when
        // the in-memory entry was lost to a relaunch.
        defer {
            responseData.removeValue(forKey: key)
            if let bodyURL = multipartTempFiles.removeValue(forKey: key) {
                try? FileManager.default.removeItem(at: bodyURL)
            }
            if let bodyPath = metadata?.bodyPath {
                try? FileManager.default.removeItem(atPath: bodyPath)
            }
        }

        // Classify FIRST via the pure `WatchConverseCompletionVerdict` (unit-
        // tested branch ordering: over-cap → certificate refusal → cancel
        // disambiguation → transport → missing response → status map → decode →
        // conversationID), then EXECUTE the verdict below. Every read that the
        // `defer` above destroys — the registry presence for the `.cancelled`
        // disambiguation and OUR per-task delegate notes — happens here, BEFORE
        // it runs (ordering contract). Each note records a reason THIS delegate
        // cancelled the task, and all of them surface as `.cancelled`, so they
        // must be consulted before that disambiguation. All are consumed
        // (removed) so the sets cannot grow across dropped tasks.
        let responseOverCap = overCapTaskKeys.remove(key) != nil
        let trustSignals = trustSignalsByTaskKey.removeValue(forKey: key) ?? .empty
        let resolved = stream?.resolve(body: responseData[key], error: error)
        let responseBody = stream == nil ? responseData[key] : resolved?.body
        let verdict = WatchConverseCompletionVerdict.make(
            metadata: metadata,
            httpStatus: (task.response as? HTTPURLResponse)?.statusCode,
            body: responseBody,
            transportError: stream == nil ? error : resolved?.error,
            registryEntryPresent: multipartTempFiles[key] != nil,
            streaming: stream != nil,
            explicitlyStopped: stream?.cancelled == true,
            responseOverCap: responseOverCap,
            trustSignals: trustSignals
        )

        // The exact user turn this task carries, when the dispatch site threaded
        // it. Nil only for a task enqueued before the wrist threaded an id at
        // all (an in-flight blob across an app upgrade); every write below then
        // falls back to the conversation-wide flip.
        let userMessageID = metadata?.userMessageID

        // What the gateway REPORTED about this turn, read from whatever body
        // arrived — non-2xx included, because a gateway can bill for work it
        // then failed to return. Never throws, never logs, and every field it
        // keeps is already bounded and control-character-scanned.
        let reported = responseBody.map(GatewayResponseMetadata.parse)
        // The ledger's view of the same completion. Nil when this task carries
        // no attempt id (a pre-upgrade blob, or a dispatch whose begin stored
        // nothing) — those land exactly as they always did.
        let observation = Self.terminalObservation(
            for: verdict,
            attemptID: metadata?.attemptID,
            completedAt: completedAt,
            reported: reported
        )

        switch verdict {
        case .cleanupOnly:
            stream?.fail()
            // Live in-process cancel (session teardown) — no agent bubble and
            // no notification, because a cancel is not a failure. But the user
            // turn is sitting at `sending` and nothing else on the wrist will
            // ever resolve it, so flip it to `failed`: that is the honest
            // terminal for a cancelled turn (a capable surface then offers
            // Retry), where leaving it `sending` is the original wrist bug in a
            // new costume — a turn that spins on every device until the
            // iPhone's next launch sweep. Mirrors `BackgroundRemoteAgent`'s
            // live-cancel arm, which likewise writes no classification: a
            // user-initiated cancel has no cause to record.
            //
            // The attempt closes as `cancelled` here rather than `failed`,
            // which is the one place the two verdicts part company: the Message
            // says what the user can still do about the turn (Retry), while the
            // attempt says what happened to the dispatch. No core landing is
            // closing this row, so it takes the standalone terminal write.
            let cid = metadata.flatMap { UUID(uuidString: $0.conversationID) }
            if cid != nil || observation != nil {
                beginPersistenceWork()
                Task {
                    if let cid {
                        if let userMessageID {
                            await ConversationStore.shared.markPendingUserTurn(messageID: userMessageID, to: "failed")
                        } else {
                            await ConversationStore.shared.markPendingUserTurns(conversationID: cid, to: "failed")
                        }
                    }
                    if let observation {
                        await ConversationStore.shared.terminalizeGatewayAttempt(observation)
                    }
                    stream?.endRecovery()
                    endPersistenceWork()
                }
            }
            return

        case .failure(let kind, let conversationID):
            stream?.fail()
            surfaceTurnFailure(
                message: failureMessage(
                    for: kind,
                    ref: (metadata?.backendRawValue).flatMap(RemoteAgentRef.init(rawString:))
                ),
                conversationID: conversationID,
                userMessageID: userMessageID,
                classification: Self.failureClassification(for: kind),
                attempt: observation, stream: stream
            )
            return

        case .reply(let reply, let cid, let stampsActiveConversation):
            // Persist the agent reply, bump the pointer, then (only on a successful
            // append) fire the haptic + notification + reverse-channel turn report.
            // Runs even for headless relaunches (no live foreground state machine).
            // Counted as persistence work so the converse wake's `.backgroundTask`
            // closure holds open until the append + notification land — returning
            // at didFinishEvents alone raced a suspend/kill against the store
            // write (the `defer` covers every exit, incl. the append-failed return).
            beginPersistenceWork()
            Task {
                defer { endPersistenceWork() }
                // Capture the appended message id so the auto-speak verdict can
                // stage the EXACT reply (id + text) — the open thread then speaks
                // this reply rather than re-deriving the latest agent bubble from a
                // not-yet-refreshed array (the follow-up stale-read bug).
                let appendedID: UUID
                do {
                    if let userMessageID {
                        // ONE save: flip THIS user turn to `sent` and insert the
                        // reply together — one CloudKit export, one reload post,
                        // and the flip is exact, so a sibling turn still in
                        // flight from the phone is left alone.
                        //
                        // `outputScanLaneID` stamps the DISPATCH-time lane so
                        // this turn is eligible for the retroactive output scan
                        // a capable device runs when the thread is next opened.
                        // The wrist itself never probes, downloads, or renders a
                        // chip — files are an iPhone/iPad/Mac capability — it
                        // only records which lane the request invited a file
                        // into. Without it the turn is invisible to the scan
                        // permanently, even though its request carried the
                        // file-delivery instruction. Nil (no ready lane at
                        // dispatch, pre-courier iPhone, or an in-flight
                        // pre-upgrade task) → unstamped, and that same dispatch
                        // named no folder either: the two are minted together
                        // (`outboxKey(forLane:conversationID:)`).
                        //
                        // `outputBoxKey` is the folder this dispatch named, read
                        // back from the task. The wrist renders no chip for it —
                        // it persists the folder so a capable device can list
                        // it. Nil is UNKNOWN, never EMPTY.
                        //
                        // `agentMessageID` is the reply id this dispatch minted
                        // and carried on the task, which is what makes the
                        // landing idempotent: a relaunched delegate replaying
                        // this completion finds the reply it would have written
                        // and returns it instead of inserting a second bubble.
                        // A pre-upgrade blob carries none and falls back to a
                        // fresh id, i.e. exactly today's behaviour.
                        appendedID = try await ConversationStore.shared.completeAgentTurn(
                            userMessageID: userMessageID,
                            userStatus: "sent",
                            agentText: reply,
                            conversationID: cid,
                            sourceDevice: "watch",
                            agentMessageID: metadata?.agentMessageID ?? UUID(),
                            outputScanLaneID: metadata?.fileTransferLaneID,
                            outputBoxKey: metadata?.outputBoxKey,
                            attempt: observation
                        ).id
                    } else {
                        // Backward-compatible landing for a task enqueued before
                        // the wrist threaded a user-turn id. Its owner turn
                        // cannot be proven, so the reply is appended on its own
                        // and the conversation-wide flip resolves whatever is
                        // still `sending` — the aliasing this branch exists to
                        // avoid, accepted only because there is nothing more
                        // precise to address.
                        WatchLog.note(.converse, "converse.bg.wideFlip")
                        appendedID = try await ConversationStore.shared.appendMessage(
                            role: "agent",
                            text: reply,
                            conversationID: cid,
                            sourceDevice: "watch",
                            outputScanLaneID: metadata?.fileTransferLaneID,
                            outputBoxKey: metadata?.outputBoxKey
                        ).id
                        await ConversationStore.shared.markPendingUserTurns(conversationID: cid, to: "sent")
                    }
                } catch ConversationStore.StoreError.attemptAlreadyTerminal {
                    // NOT a failure and not a lost reply: this attempt was
                    // already concluded, so this callback is a duplicate or a
                    // late replay of one that already landed. Nothing is
                    // written, nothing is recreated, and — load-bearing on the
                    // wrist — no second banner is posted for a reply the user
                    // has already been shown.
                    WatchLog.note(.converse, "converse.bg.duplicateLanding")
                    stream?.fail()
                    stream?.endRecovery()
                    return
                } catch {
                    // Append failed (e.g. the conversation was deleted on another
                    // device mid-flight, or the exact user turn this reply answers
                    // was). Don't claim success — and don't leave the user turn
                    // spinning either: the turn is over whichever way the
                    // persistence went. No classification: the gateway answered,
                    // so there is no gateway-side cause to record.
                    //
                    // The observation still rides along, and it still says
                    // `succeeded`: the outcome describes the gateway hop, not
                    // what this device could do with the answer afterwards.
                    WatchLog.error(.converse, "converse.bg.appendFail")
                    stream?.fail()
                    surfaceTurnFailure(
                        message: String(localized: "watch.error.invalidResponse", defaultValue: "Couldn't read the reply from your AI.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                        conversationID: cid,
                        userMessageID: userMessageID,
                        attempt: observation, stream: stream
                    )
                    return
                }
                stream?.endRecovery()
                // If Stop raced the save, keep the already-committed
                // answer silent. No sound, haptic or notification.
                guard stream?.cancelled != true else { return }

                // Reply-time pointer refresh — IMPLICIT turns only (the resolver's
                // verdict rides the metadata). Old in-flight blobs decode nil →
                // no stamp: the pre-hop stamp already ran for implicit turns, so
                // one missed reply-time refresh is benign (the TTL window just
                // isn't extended by this reply).
                if stampsActiveConversation {
                    WatchSettingsReader.shared.refreshActiveConversationIfCurrent(cid)
                }

                // Success haptic (best-effort; app may still be suspended).
                await MainActor.run {
                    WKInterfaceDevice.current().play(.success)
                    WatchRecordingService.shared.handleBackgroundReply(reply, conversationID: cid, messageID: appendedID)
                }

                // Reverse channel to the iPhone — Diagnostics reads it as
                // the Watch-turn recency. This is the SINGLE success funnel: every
                // Watch turn (voice, typed, Ask, deferred relay drain) resolves
                // through this converse completion, so the one call here covers
                // them all. A future reply path that bypasses the uploader must
                // call `reportSuccessfulTurn()` itself or the phone undercounts.
                WatchSessionManager.shared.reportSuccessfulTurn()

                // Local reply notification. In a multi-gateway setup (≥2
                // configured) the title names the bound gateway so the
                // wrist banner says which agent answered; else the generic string.
                //
                // The SHORT form: a notification title on a watch face is a single
                // line beside the app icon and the timestamp, and a custom name may
                // be up to 40 characters. A title truncated by the system reads as
                // an unfinished sentence; one truncated to a known budget reads as
                // a name.
                let replyTitle: String = {
                    guard WatchSettingsReader.shared.configuredBackendRefs().count >= 2,
                          let raw = metadata?.backendRawValue,
                          let ref = RemoteAgentRef(rawString: raw) else {
                        return String(localized: "remoteAgent.notification.reply.title", defaultValue: "Reply from your AI", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                    }
                    return RemoteAgentRefMetadata.shortDisplayName(
                        for: ref,
                        customs: WatchSettingsReader.shared.customGateways
                    )
                }()
                // The body is the agent's reply — untrusted text on an OS-owned,
                // app-branded surface that persists in Notification Center and
                // mirrors to the paired iPhone's lock screen. `notificationPreview`
                // keeps link labels, projects to one line without control or bidi scalars and
                // takes the cut ITSELF: cutting first can sever a bidi opener
                // from its terminator and leave the opener governing everything
                // the banner still shows. The stored reply is untouched.
                postNotification(
                    title: replyTitle,
                    body: ReplySanitizer.notificationPreview(
                        reply,
                        maxLength: Constants.replyNotificationBodyCharacterCount,
                        // A reply of nothing but control scalars projects to
                        // empty, and a BLANK banner reads as a bug in Conduck
                        // rather than as a bad reply.
                        fallback: String(localized: "remoteAgent.notification.reply.emptyBody",
                                         defaultValue: "Your AI replied. Open Conduck to read it.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                    ),
                    conversationID: cid,
                    backendRef: metadata?.backendRawValue
                )
            }
        }
    }

    /// Copy + forensics for a classified converse failure — the execution half
    /// of `WatchConverseCompletionVerdict.FailureKind`. The verdict stays pure;
    /// the localized strings and the per-branch log lines live here.
    /// `ref` is the gateway this wrist turn was bound to, recovered from the
    /// task metadata by the caller. It decides whether a remedy names a machine
    /// the reader operates: this body mirrors to the paired iPhone's lock screen
    /// and is frequently the only place the verdict is read, so "check the
    /// gateway logs" reaching someone who runs no server costs them the turn.
    private func failureMessage(for kind: WatchConverseCompletionVerdict.FailureKind,
                                ref: RemoteAgentRef?) -> String {
        switch kind {
        case .transport(let error):
            WatchLog.error(.converse, "converse.bg.transport", ["domain": (error as NSError).domain, "code": (error as NSError).code])
            // Honest connectivity copy (incl. the watchOS companion-routing trap:
            // a nearby powered-on iPhone with no internet sinks the Watch's own
            // request — see WatchNetworkFailureCopy). Non-connectivity transport
            // errors keep the generic fallback.
            return WatchNetworkFailureCopy.transportFailureMessage(
                for: error,
                fallback: String(localized: "error.unreachable.retry", defaultValue: "Couldn't reach your AI. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .responseOverCap:
            // A body past `Constants.maxBackgroundResponseBytes` — the reply is
            // unreadable, not unreachable, so it takes the same copy as an
            // undecodable one (the iPhone lane's `.remoteAgentInvalidResponse`).
            // The point of the branch is that the turn FAILS VISIBLY, with the
            // ordinary Retry affordance, instead of vanishing as a cancel.
            WatchLog.error(.converse, "converse.bg.overcap")
            return String(localized: "watch.error.invalidResponse", defaultValue: "Couldn't read the reply from your AI.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .certificateUntrusted:
            // ONE cause, ONE wording: the shared text every other surface renders,
            // in its wrist form (the three server-side routes don't fit here, so it
            // points at the phone that can show them). Never "check the server is
            // running", never "not trusted yet", never a retry prompt — the fix is
            // on the server and nothing on the watch can change the outcome.
            WatchLog.error(.converse, "converse.bg.certUntrusted")
            return CertificateTrustCopy.untrustedRefusalCompact
        case .certificatePinMismatch:
            // Kept APART from the untrusted case even though neither is fixable
            // from the wrist: the user hears which problem to go fix, not a guess.
            WatchLog.error(.converse, "converse.bg.certMismatch")
            return WatchNetworkFailureCopy.certificatePinMismatchMessage
        case .certificateKeyUnpinnable:
            // Apart from both for the same reason: the wrist can't fix any of
            // them, but the user still hears WHICH problem to go fix — and this
            // one must not borrow the interception warning.
            WatchLog.error(.converse, "converse.bg.certKeyUnpinnable")
            return WatchNetworkFailureCopy.certificateKeyUnpinnableMessage
        case .insecureConnectionBlocked:
            // The SAME wrist string the transport arm renders for -1022, because
            // it is the same fact arriving by a different route — this kind is
            // only reachable when a trust note happened to be left on the task.
            WatchLog.error(.converse, "converse.bg.insecureBlocked")
            return String(localized: "watch.error.insecureBlocked.v2",
                          defaultValue: "Apple blocked this connection — the address isn't encrypted. Fix it on your iPhone.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .cancelledAcrossLaunch, .missingHTTPResponse:
            return String(localized: "error.unreachable.retry", defaultValue: "Couldn't reach your AI. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .classifiedBody(let classified):
            // Metadata only — the numeric code and the frozen wire code. The body
            // that produced this is never logged (it is an agent reply / server
            // error text).
            WatchLog.error(.converse, "converse.bg.bodyClassified", [
                "code": classified.appError.errorCode,
                "wire": classified.wireCode?.rawValue ?? "none"
            ])
            if case .remoteAgentStreamInterrupted = classified.appError {
                return String(localized: "watch.stream.interrupted",
                              defaultValue: "The reply was interrupted. Only part of it may have played.",
                              bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            }
            if case .remoteAgentStreamingUnsupported = classified.appError {
                return String(localized: "watch.stream.unsupported",
                              defaultValue: "This AI needs complete replies. Turn off streaming for it on iPhone.",
                              bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            }
            // Same rendering contract as the status arm below: let
            // `descriptionWithRecovery` append this code's OWN remedy and drop the
            // generic "Try again." — these classifications are terminal for the
            // turn as sent (an unsupported image, a model that does not exist, a
            // history that does not fit), so inviting a bare retry would loop the
            // wrist forever. Hostname-free: every arm returns fixed copy, which
            // matters because this text mirrors to the paired iPhone's lock screen.
            let body = classified.appError.descriptionWithRecovery(for: ref)
            return body.isEmpty
                ? String(localized: "error.unreachable.retry", defaultValue: "Couldn't reach your AI. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                : body
        case .httpStatus(let status):
            WatchLog.error(.converse, "converse.bg.http", ["status": status])
            // A bare status is not a verdict. Rendering one line of connectivity
            // copy for EVERY non-2xx drops the cause and invites a retry on the
            // terminal ones — 402 (out of credits) and 429 (rate limited) refuse
            // identically every time, so the wrist would loop forever on them.
            // Route through the SAME map the phone and CarPlay lanes use, so one
            // status means one verdict on every surface, and let
            // `descriptionWithRecovery` decide the wording: it appends each
            // code's own remedy and DROPS the generic "Try again." precisely so a
            // terminal refusal cannot pick one up. The Watch's Retry affordance
            // is drawn separately, so nothing here needs to invite one.
            //
            // Hostname-free: every arm of the map returns fixed copy (the
            // fallback interpolates the numeric code only), which is what the
            // wrist requires — this text mirrors to the paired iPhone's lock
            // screen, readable without an unlock.
            guard let error = RemoteAgentStatusMap.unified.map(status) else {
                // 2xx cannot reach a failure verdict; keep the old line as the
                // impossible-case fallback rather than inventing new copy.
                return String(localized: "error.unreachable.retry", defaultValue: "Couldn't reach your AI. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            }
            let body = error.descriptionWithRecovery(for: ref)
            return body.isEmpty
                ? String(localized: "error.unreachable.retry", defaultValue: "Couldn't reach your AI. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                : body
        case .undecodableReply:
            return String(localized: "watch.error.invalidResponse", defaultValue: "Couldn't read the reply from your AI.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .noConversationID:
            // anti-phantom-reply: a decoded reply with no home (metadata
            // decode failed) surfaces a soft failure instead of a success
            // notification for a turn that isn't in any thread.
            WatchLog.error(.converse, "converse.bg.noConvID")
            return String(localized: "error.unreachable.retry", defaultValue: "Couldn't reach your AI. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }

    /// The stored failure classification for a converse verdict — written
    /// alongside the `failed` flip so a wrist turn EXPLAINS itself when the user
    /// later opens the thread on a device that renders the reason.
    ///
    /// Deliberately narrow: only the two kinds that already hold an exact
    /// `AppError` produce one. Everything else returns nil, which is itself a
    /// valid classification (a generic failure), because guessing a code from a
    /// transport error or a certificate refusal would pin the row on copy the
    /// wrist cannot prove. `failTurn`'s richest-wins upgrade means a nil write
    /// never overwrites a better classification another surface already stored.
    private static func failureClassification(
        for kind: WatchConverseCompletionVerdict.FailureKind
    ) -> ConversationStore.TurnFailureClassification? {
        switch kind {
        case .classifiedBody(let classified):
            return ConversationStore.TurnFailureClassification(
                failureCode: classified.appError.errorCode,
                wireCode: classified.wireCode?.rawValue
            )
        case .httpStatus(let status):
            guard let error = RemoteAgentStatusMap.unified.map(status) else { return nil }
            return ConversationStore.TurnFailureClassification(failureCode: error.errorCode)
        case .transport, .responseOverCap, .certificateUntrusted, .certificatePinMismatch,
             .certificateKeyUnpinnable, .insecureConnectionBlocked, .cancelledAcrossLaunch,
             .missingHTTPResponse, .undecodableReply, .noConversationID:
            return nil
        }
    }

    /// The LEDGER's reading of a converse completion — a pure translation of the
    /// verdict, kept beside `failureClassification` and unit-tested the same way
    /// (`WatchConverseCompletionVerdictTests`), so the wrist's measurement can
    /// never drift from the verdict the user is shown.
    ///
    /// Nil for a task carrying no attempt id: a pre-upgrade blob and a dispatch
    /// whose begin stored nothing must land exactly as they always did, and
    /// neither may fabricate a row after the fact.
    ///
    /// THE FOUR OUTCOMES ARE NOT INTERCHANGEABLE:
    /// - `.reply` is the only `succeeded` — the strict decoder accepted an answer.
    /// - `.cleanupOnly` is `cancelled`: the registry entry was still present, so
    ///   a live in-process cancel stopped this turn.
    /// - `.cancelledAcrossLaunch` is `unknown`, NOT `cancelled` and NOT `failed`.
    ///   Every background task comes back cancelled after a force-quit, and the
    ///   claim that would have said whether a user meant it died with the old
    ///   process. `unknown` is the honest record of an authoritative terminal
    ///   callback that could not be classified; the Message stays `failed` so
    ///   the Retry chip still appears, exactly as today.
    /// - everything else is `failed`, carrying Conduck's OWN `AppError.errorCode`
    ///   where one was proven — never a status, a wire string or a server message.
    ///   The certificate and over-cap kinds belong here rather than with the
    ///   cancellations even though they arrive as `URLError.cancelled`: the
    ///   delegate refused the task for a stated reason, which is a failure.
    static func terminalObservation(
        for verdict: WatchConverseCompletionVerdict,
        attemptID: UUID?,
        completedAt: Date,
        reported: GatewayResponseMetadata?
    ) -> TerminalAttemptObservation? {
        guard let attemptID else { return nil }
        let outcome: GatewayAttemptOutcome
        var appErrorCode: Int?
        switch verdict {
        case .reply:
            outcome = .succeeded
        case .cleanupOnly:
            outcome = .cancelled
        case .failure(.cancelledAcrossLaunch, _):
            outcome = .unknown
        case .failure(let kind, _):
            outcome = .failed
            appErrorCode = failureClassification(for: kind)?.failureCode
        }
        return TerminalAttemptObservation(
            attemptID: attemptID,
            completedAt: completedAt,
            outcome: outcome,
            appErrorCode: appErrorCode,
            metadata: reported
        )
    }

    // MARK: - Failure funnel

    /// Surface a failed background turn THREE ways: flip the user turn to
    /// `failed` in the store, route the message into the live
    /// `WatchRecordingService` state machine (mirroring how
    /// `handleBackgroundReply` lands successes), AND post the notification.
    /// Load-bearing for the foreground case: `WatchNotificationDelegate`
    /// suppresses ALL foreground banners, so without the state transition a
    /// user watching the live "Thinking…" spinner gets ZERO feedback and
    /// `.waiting` persists until pop/relaunch (the 600 s stale-guard only runs
    /// on restore-from-idle). `conversationID` nil = unmatchable turn (STT
    /// tasks / a failed metadata decode) — the service still transitions a
    /// live waiting/uploading machine, it just can't conversation-match, and
    /// there is no turn to flip.
    ///
    /// The store write is the DURABLE half and runs on every path, including
    /// the ones with no live machine to talk to: it is what makes a dropped
    /// wrist turn readable as "Not sent" on the phone hours later instead of
    /// spinning forever. Exact-message flip when the dispatch site threaded the
    /// id; conversation-wide fallback only for pre-upgrade in-flight blobs.
    /// `userMessageID` / `classification` / `attempt` default to nil for the STT
    /// callers, which pass `conversationID: nil` and therefore write nothing at
    /// all — an STT failure happens BEFORE any user turn exists, and before any
    /// gateway attempt does.
    ///
    /// `attempt` rides the SAME save as the classification whenever there is an
    /// exact turn to join it to, so a failed wrist turn and its measurement land
    /// together or not at all. The two fallbacks below close the row on its own
    /// instead: a conversation-wide flip has no exact turn to join, and a
    /// verdict with no conversation at all has nothing to flip.
    private func surfaceTurnFailure(
        message: String,
        conversationID: UUID?,
        userMessageID: UUID? = nil,
        classification: ConversationStore.TurnFailureClassification? = nil,
        attempt: TerminalAttemptObservation? = nil,
        stream: WatchReplyStream? = nil
    ) {
        // Counted as persistence work so a background wake's `.backgroundTask`
        // closure holds open until the failure lands in the live state machine.
        beginPersistenceWork()
        Task { @MainActor in
            let live = WatchRecordingService.shared.liveReply
            if stream?.cancelled != true, live == nil || live === stream {
                WatchRecordingService.shared.handleBackgroundFailure(message, conversationID: conversationID)
            }
            endPersistenceWork()
        }
        if let conversationID {
            // Same counter, separate task: the store write must also hold the
            // wake open, and it must not be serialized behind the state-machine
            // hop.
            beginPersistenceWork()
            Task {
                if let userMessageID {
                    await ConversationStore.shared.failTurn(
                        messageID: userMessageID,
                        classification: classification,
                        attempt: attempt
                    )
                } else {
                    await ConversationStore.shared.failPendingUserTurns(
                        conversationID: conversationID,
                        classification: classification
                    )
                    if let attempt {
                        await ConversationStore.shared.terminalizeGatewayAttempt(attempt)
                    }
                }
                stream?.endRecovery()
                endPersistenceWork()
            }
        } else if let attempt {
            // No conversation to write against — a metadata decode that lost the
            // id, on a task that nonetheless carried one. The turn is
            // unreachable, but the attempt is still an attempt, and leaving the
            // row open would report this device's own confusion as an
            // indefinitely `unconfirmed` dispatch.
            beginPersistenceWork()
            Task {
                await ConversationStore.shared.terminalizeGatewayAttempt(attempt)
                endPersistenceWork()
            }
        }
        postNotification(title: String(localized: "Conduck", bundle: AppLocalization.bundle, locale: AppLocalization.locale), body: message)
    }

    // MARK: - Notifications

    /// `conversationID` / `backendRef` (both optional) are stamped into
    /// `content.userInfo` so a TAP on a suspended-reply banner can deep-link into
    /// the exact thread (`WatchNotificationDelegate.didReceive` →
    /// `WatchReplyDeepLinkCoordinator`). Failure notifications pass nil (no thread
    /// to open). The keys are read back in `ConduckWatchApp`.
    static let notificationConversationIDKey = "conduck.notification.conversationID"
    static let notificationBackendRefKey = "conduck.notification.backendRef"

    private func postNotification(
        title: String,
        body: String,
        conversationID: UUID? = nil,
        backendRef: String? = nil
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        var userInfo: [String: Any] = [:]
        if let conversationID {
            userInfo[Self.notificationConversationIDKey] = conversationID.uuidString
        }
        if let backendRef {
            userInfo[Self.notificationBackendRefKey] = backendRef
        }
        if !userInfo.isEmpty {
            content.userInfo = userInfo
        }

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request)
    }
}
