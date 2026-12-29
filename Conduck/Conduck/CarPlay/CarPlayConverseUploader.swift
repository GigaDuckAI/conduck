// SPDX-License-Identifier: Apache-2.0

// Conduck
// CarPlayConverseUploader.swift
//
// Background URLSession + delegate for the CarPlay agent converse hop
// (`POST /v1/chat/completions`). A SECOND background session alongside the iOS
// `.converse` one (`BackgroundRemoteAgent`); routed by a distinct identifier
// (`Constants.remoteAgentCarPlayConverseSessionIdentifier`) so deliveries never
// cross-talk. Mirrors `WatchAudioUploader.uploadConverse` + its converse
// completion path structurally:
//   - build the request via shared `ConverseRequest` + `RemoteAgentClient.assembleMessages`
//   - write the body to a temp file (background uploads require a file URL)
//   - stamp `RemoteAgentBackgroundMetadata` (bodyPath + conversationID + backend)
//     onto `taskDescription` for cross-launch recovery
//   - cert-pin per-challenge via `RemoteAgentTrustEvaluator` (reading the CURRENT
//     fingerprint, not a once-built evaluator, so a cold-launch resume re-reads it)
//   - decode `ConverseResponse.firstReplyContent`, append the AGENT turn ONCE
//     (single owner — the delegate), bump the active-conversation pointer
//   - `defer`-remove the body temp file on EVERY path
//
// A complete reply uses the system's background transfer service. Live
// speech needs an independent foreground session because that service can
// buffer the entire response. Both use the same delegate, ledger and single
// durable landing. Leaving for Maps cuts audio and leaves the original POST
// running, never sends a replacement. For a live request iOS sets the limit
// on background time. A process exit leaves only exact recovery IDs.
//
// Only a matching live voice session can receive provisional deltas. They
// are never appended to the conversation. A complete answer is saved once
// and heard only to the extent it wasn't already spoken.
//
// Privacy invariants (see docs/ai-context/spec.md): the bearer
// token is NEVER logged; reply bodies / gateway URLs are never logged.
//
// This lane is also one of the four terminal owners of the gateway-attempt
// ledger (`ConversationStore+GatewayAttempts.swift`): it opens the attempt at
// the final pre-transport boundary and closes it from THIS delegate, never from
// the recording service. Three properties of the ledger shape the code below:
//   - MEASUREMENT NEVER OUTRANKS THE TURN. A begin that stores nothing returns
//     nil and the dispatch proceeds with its id-less metadata variant; both
//     variants are therefore encoded BEFORE the insert, because a local encode
//     failure between the insert and `task.resume()` would strand a phantom
//     `inFlight` row for a turn that never left.
//   - THE LEDGER IS CONTENT-FREE. What crosses into it is the ref's raw slot
//     string, the surface, the input mode and whatever `GatewayResponseMetadata`
//     kept from the response body — never a URL, host, token, reply, provider
//     message or HTTP status.
//   - A CANCEL THAT BEATS THE INSERT STILL STOPS THE DISPATCH. The driver's End
//     can land while this file is awaiting the store, when there is no task yet
//     to cancel, so `cancel(turnToken:)` marks the token and the uploader
//     rechecks it immediately before creating the task.

#if os(iOS)
import Foundation
import UserNotifications

/// Background URLSession singleton + delegate for the CarPlay converse hop.
/// `nonisolated final class @unchecked Sendable` because URLSession delegate
/// callbacks are nonisolated by contract (mirrors `BackgroundRemoteAgent`).
nonisolated final class CarPlayConverseUploader: NSObject, @unchecked Sendable {
    static let shared = CarPlayConverseUploader()

    /// Background URLSession identifier. MUST match the value wired into
    /// `ConduckApp.backgroundTask(.urlSession(...))` or the system never
    /// routes a relaunch completion back to this delegate.
    static let sessionIdentifier = Constants.remoteAgentCarPlayConverseSessionIdentifier

    // MARK: - Active-turn handoff (drives the speak-or-sync decision)

    /// The live recording service for the connected CarPlay scene, set when a
    /// session starts and cleared on session end / scene disconnect. Weak so a
    /// scene teardown doesn't leak the service. Touched only on the main actor
    /// (set from `CarPlayRecordingService`; read inside a `MainActor.run` hop
    /// in the completion handler). Guarded by `stateLock` for the cross-thread
    /// read of the identity check below.
    private weak var activeService: CarPlayRecordingService?

    // Task numbers are session-local (often 1 for every live reply).
    // Include the session identity in ALL registries, including trust.
    private struct TaskKey: Hashable {
        let session: ObjectIdentifier
        let identifier: Int

        init(_ session: URLSession, _ task: URLSessionTask) {
            self.session = ObjectIdentifier(session)
            identifier = task.taskIdentifier
        }
    }

    /// The conversation + turn token of the in-flight CarPlay turn whose reply
    /// this delegate should attempt to SPEAK (foreground + matching). A reply
    /// that does not match (stale turn, or the session moved on) is persisted
    /// + synced only. Set on `register`, compared on completion.
    private struct InFlightTurn {
        let task: URLSessionTask
        let lease: StreamLease?
        let conversationID: UUID
        /// Monotonic token minted by the recording service per turn — the
        /// stale-reply guard. A reply for an old `turnToken` never speaks even
        /// if the conversation matches.
        let turnToken: UInt64
    }

    /// Lives through the final store write, even if the driver leaves the
    /// scene. System expiration ends just the execution allowance. No second
    /// request is safe once the first might have reached a tool or model.
    @MainActor
    private final class StreamLease {
        private let messageID: UUID
        private let attemptID: UUID
        private let allowance = ReplyExecutionAllowance()

        init(messageID: UUID, attemptID: UUID) {
            self.messageID = messageID
            self.attemptID = attemptID
            ForegroundReplyRecovery.shared.begin(messageID: messageID, deliveryAttemptID: attemptID)
        }

        func end() {
            ForegroundReplyRecovery.shared.end(messageID: messageID, deliveryAttemptID: attemptID)
            allowance.end()
        }
    }

    private let stateLock = NSLock()
    private var inFlight: [TaskKey: InFlightTurn] = [:]
    /// Bounded by `Constants.maxBackgroundResponseBytes` — see `overCapTaskIDs`.
    private var responseBuffers: [TaskKey: Data] = [:]
    private var bodyURLs: [TaskKey: URL] = [:]

    /// The trust verdicts each in-flight task's server-trust challenge reached,
    /// stored WHOLE. A background session hands the completion callback nothing
    /// but a `URLError`, so this registry is the only place the verdict survives
    /// — and it keeps all four together for the reason `AttemptTrustSignals`
    /// exists: split across separate sets, a lane can pair one verdict with
    /// another and, worse, silently drop `pinComparisonUnsupported`, which is the
    /// only thing separating "Conduck cannot hash this key" from "your connection
    /// may be intercepted". Kept in lockstep with
    /// `BackgroundRemoteAgent.trustSignalsByTaskID` — the two converse lanes must
    /// label a refused certificate identically, or the same MITM reads as
    /// "untrusted certificate" in the app and "tap to retry" in the car. Guarded
    /// by `stateLock` like every other registry here.
    private var trustSignalsByTaskID: [TaskKey: RemoteAgentTrustEvaluator.AttemptTrustSignals] = [:]

    /// Task identifiers whose response body exceeded
    /// `Constants.maxBackgroundResponseBytes` and were cancelled for it. Needed
    /// for the same reason as `trustSignalsByTaskID`: a bare `task.cancel()` is
    /// indistinguishable from the driver pressing End.
    private var overCapTaskIDs = Set<TaskKey>()

    /// Turn tokens whose dispatch has been CANCELLED — the pending-dispatch
    /// cancel claim. `cancel(turnToken:)` marks a token here unconditionally,
    /// because at that moment there may be no task to cancel: the token is
    /// minted by the recording service several awaits before `uploadConverse`
    /// reaches `task.resume()`, and the awaited ledger insert widens that window
    /// further. `uploadConverse` consults and consumes the mark immediately
    /// before creating the task; the completion `defer` clears the mark of a
    /// turn that did dispatch.
    ///
    /// KEYED ON THE TURN TOKEN, not the user message id (which the phone lane
    /// uses), because the token IS this surface's exact registration: the
    /// service mints one per turn, monotonically and PROCESS-WIDE (see
    /// `CarPlayRecordingService.turnTokenCounter` — the mint outlives the
    /// per-scene service precisely because this set outlives it), and
    /// `endSession` cancels exactly the token it is ending. A token is
    /// therefore spent at most once in the process, so a mark left behind can
    /// never name a later turn — it can only take up room. `endSession` marks
    /// its last token whether or not that turn is still live, so leftovers are
    /// routine; `cancelClaimCeiling` is what bounds them.
    ///
    /// A MARK IS NEVER DROPPED ON ANOTHER TURN'S BEHALF. Ordering by token said
    /// nothing about whether the older turn had finished: an abandoned chat can
    /// sit suspended above `uploadConverse` for as long as the file-lane
    /// revalidation and the outbox mint take, and a newer turn reaching its own
    /// recheck first would prune the older turn's claim on the way past. The
    /// older task then resumed, found no claim, and dispatched the transcript
    /// the driver had ended the session on.
    private var pendingDispatchCancels = Set<UInt64>()

    /// Turn tokens whose PRE-DISPATCH attempt is still outstanding: minted, and
    /// not yet past the recheck in `uploadConverse` that consumes their claim.
    /// Registered at the ONE mint site (`CarPlayRecordingService.mintTurnToken`
    /// is called by `startConverseHop`, which pairs `beginPendingDispatch` with
    /// a `defer`-ed `endPendingDispatch`), so the window this covers is exactly
    /// "a turn that could still ask whether it was cancelled".
    ///
    /// WHY THE CEILING NEEDS THIS. `cancelClaimCeiling` bounds the mark set by
    /// AGE, and age is a heuristic for orphanhood, not a proof of it: the
    /// oldest mark is normally the one whose turn finished long ago, but it is
    /// also exactly the mark of a turn suspended since before every other one
    /// started. Thirty-two newer cancellations on one long drive then evicted
    /// the claim standing in front of an abandoned upload, and the resumed turn
    /// found nothing and dispatched the transcript the driver had ended on.
    /// A mark is now dropped only when its attempt is PROVEN gone — the hop
    /// that owns the token has exited — and the ceiling picks its victims from
    /// what is left.
    private var outstandingDispatchTokens = Set<UInt64>()

    /// Drain bookkeeping for the `.backgroundTask(.urlSession)` wake handler
    /// (mirrors `BackgroundRemoteAgent`): waiters registered by
    /// `handleBackgroundEvents()`, resumed only when the system has delivered
    /// every queued delegate callback (`urlSessionDidFinishEvents`) AND every
    /// persistence task those callbacks spawned (reply append / status flip /
    /// failure notification) has completed — the OS may suspend/kill the
    /// process the moment the closure returns. All three are queue-confined
    /// (the delegate OperationQueue underlies `queue`).
    private var drainWaiters: [() -> Void] = []
    private var didFinishBackgroundEvents = false
    private var pendingPersistenceCount = 0
    // Delegate-queue confined, including the incremental parser. No lock is
    // held across parsing an arbitrary amount of incoming data.
    private var eventStreams: [TaskKey: ConverseEventStream] = [:]
    private var speechBytes: [TaskKey: Int] = [:]
    private var leasesAwaitingSave: [StreamLease] = []

    private let queue = DispatchQueue(label: Constants.identityNamespace + ".carplay.converse.bg")

    fileprivate lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.timeoutIntervalForRequest = Constants.remoteAgentConverseRequestTimeout
        config.timeoutIntervalForResource = Constants.remoteAgentConverseResourceTimeout

        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        opQueue.underlyingQueue = queue
        return URLSession(configuration: config, delegate: self, delegateQueue: opQueue)
    }()

    // A new connection pool per stream prevents cross-gateway trust reuse.
    // The delegate queues all target the same serial dispatch queue.
    @MainActor private func liveSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = Constants.remoteAgentConverseRequestTimeout
        config.timeoutIntervalForResource = Constants.remoteAgentConverseResourceTimeout
        #if CONDUCK_TESTING
        if let testProtocol { config.protocolClasses = [testProtocol] }
        #endif
        let callbacks = OperationQueue()
        callbacks.maxConcurrentOperationCount = 1
        callbacks.underlyingQueue = queue
        return URLSession(configuration: config, delegate: self, delegateQueue: callbacks)
    }

    private override init() { super.init() }

    #if CONDUCK_TESTING
    private var testStore: ConversationStore?
    private var testProtocol: URLProtocol.Type?
    init(store: ConversationStore, protocolClass: URLProtocol.Type) {
        testStore = store
        testProtocol = protocolClass
        super.init()
    }
    #endif

    private var store: ConversationStore {
        #if CONDUCK_TESTING
        if let testStore { return testStore }
        #endif
        return .shared
    }

    // MARK: - SwiftUI backgroundTask entry

    /// Bridge system-relaunch events into this singleton. Touching `session`
    /// re-attaches our delegate, which drains pending `didCompleteWithError`
    /// callbacks (incl. the body-cleanup defer + the agent-turn append) —
    /// then AWAIT until the drain is complete (`urlSessionDidFinishEvents` +
    /// all persistence work), so the system can't suspend/kill the process
    /// while the reply append is still in flight (wake-handler race).
    func handleBackgroundEvents() async {
        _ = session
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.drainWaiters.append { continuation.resume() }
                // didFinishEvents may already have fired before this waiter
                // registered (same serial queue, racing arrival) — check now.
                self.resumeDrainWaitersIfReady()
            }
        }
    }

    // MARK: - Drain bookkeeping (queue-confined)

    /// Mark one persistence task started. MUST be called on `queue` (delegate
    /// callbacks already are).
    private func beginPersistenceWork() {
        pendingPersistenceCount += 1
    }

    /// Mark one persistence task finished; resume drain waiters if ready.
    /// Safe from any context.
    private func endPersistenceWork() {
        queue.async {
            self.pendingPersistenceCount -= 1
            self.resumeDrainWaitersIfReady()
        }
    }

    /// Resume the `.backgroundTask` waiters when events finished AND no
    /// persistence task is still running. MUST be called on `queue`.
    ///
    /// FLAG LIFECYCLE: `didFinishBackgroundEvents` is consumed (reset) here on
    /// the resume path — see `BackgroundRemoteAgent.resumeDrainWaitersIfReady`
    /// for the full rationale. RESIDUAL WINDOW (accepted): a didFinishEvents
    /// that fires with no waiter registered (launch-time materialization
    /// draining leftovers) leaves the flag armed, so the NEXT wake's waiter
    /// resumes early once — a one-shot regression to pre-await behavior, never
    /// a hang; the persistence counter still gates in-flight writes.
    private func resumeDrainWaitersIfReady() {
        guard pendingPersistenceCount == 0 else { return }
        if !leasesAwaitingSave.isEmpty {
            let leases = leasesAwaitingSave
            leasesAwaitingSave.removeAll()
            Task { @MainActor in
                for lease in leases { lease.end() }
            }
        }
        guard didFinishBackgroundEvents, !drainWaiters.isEmpty else { return }
        didFinishBackgroundEvents = false
        let waiters = drainWaiters
        drainWaiters = []
        for waiter in waiters { waiter() }
    }

    /// Conversations with a LIVE converse task on this background session
    /// (running OR suspended), each mapped to whether that task's request body
    /// has LEFT THE DEVICE. Mirrors `BackgroundRemoteAgent.liveConversationIDs`
    /// — consumed by the launch-time stale-`sending` sweep (which reads the
    /// keys, so it never flips a turn whose task is still in flight) and by the
    /// in-flight registry (which reads the value).
    ///
    /// CARRYING THE FLAG IS REQUIRED HERE, not optional, even though nothing on
    /// the head unit changes: this probe feeds the SAME registry the phone
    /// thread reads, so a CarPlay-owned turn that reported no departure fact
    /// would render "Sending…" on the phone for its whole life. The threshold
    /// matches the phone lane's display latch — whole body, falling back to any
    /// byte when the expected length is unknown — because a single registry
    /// field read by a single row cannot mean two different things depending on
    /// which session filled it in.
    ///
    /// This lane keeps NO in-process latch: the task counters are the only
    /// source, which is correct for a surface whose delegate does not observe
    /// upload progress and whose turns the driver cannot stop.
    func liveConversationIDs() async -> [UUID: Bool] {
        let tasks = await session.allTasks + liveStreamTasks()
        var live: [UUID: Bool] = [:]
        for task in tasks {
            guard let id = task.taskDescription
                .flatMap({ try? RemoteAgentBackgroundMetadata.decode($0) })
                .flatMap({ UUID(uuidString: $0.conversationID) }) else { continue }
            let expected = task.countOfBytesExpectedToSend
            let sent = task.countOfBytesSent
            let departed = expected > 0 ? sent >= expected : sent > 0
            live[id] = (live[id] ?? false) || departed
        }
        return live
    }

    /// The attempt ids this device currently holds a live converse task for, for
    /// the dashboard's read-time overlay only.
    ///
    /// Read from `taskDescription` rather than an in-memory registry for the
    /// case the overlay exists to survive: after a relaunch the registries are
    /// empty while the tasks are not, and an attempt whose row is still
    /// `inFlight` would otherwise read as stale the moment the app was killed
    /// mid-turn. PROCESS-LOCAL BY CONSTRUCTION — attempts sync across devices
    /// and `URLSession` registries do not, so this may drive a display and must
    /// never drive a write.
    func liveAttemptIDs() async -> Set<UUID> {
        let tasks = await session.allTasks + liveStreamTasks()
        var live: Set<UUID> = []
        for task in tasks {
            guard let attemptID = task.taskDescription
                .flatMap({ try? RemoteAgentBackgroundMetadata.decode($0) })?
                .attemptID else { continue }
            live.insert(attemptID)
        }
        return live
    }

    private func liveStreamTasks() -> [URLSessionTask] {
        stateLock.withLock {
            inFlight.values.compactMap { $0.lease == nil ? nil : $0.task }
        }
    }

    // MARK: - Active service registration (main-actor only)

    /// The recording service registers itself as the speak target for the
    /// life of a session. Cleared on session end / scene disconnect so a
    /// reply that lands after the session ended takes the silent persist-only
    /// path (the unsolicited-audio guard).
    @MainActor
    func setActiveService(_ service: CarPlayRecordingService?) {
        stateLock.lock()
        activeService = service
        stateLock.unlock()
    }

    // MARK: - Upload

    /// Issue the CarPlay converse turn over the background session. The user
    /// turn is expected to ALREADY be appended to the store by the caller (so
    /// the store is authoritative even if the reply never lands). Builds the
    /// request body, writes it to a tmp file, stamps recovery metadata, and
    /// starts the upload.
    ///
    /// Client-owned history: a STATELESS request carrying the FULL trimmed
    /// `messages[]`. No session header, no `conversation` field, no 423/lock.
    ///
    /// ASYNC because the gateway-attempt row is opened HERE, at the final
    /// pre-transport boundary — after every gateway, lane, history and body
    /// preflight has already succeeded, so a local preparation failure is never
    /// recorded as gateway usage, and before the task exists, so nothing can
    /// dispatch unmeasured. The caller is already in an async context.
    ///
    /// - Throws: `AppError.remoteAgentInvalidResponse` if metadata/body encoding
    ///   fails (the caller maps it to an error TTS + session end), or
    ///   `CancellationError` when the driver ended the session while this was
    ///   awaiting the store — the session is already torn down, so the caller
    ///   must return silently rather than speak a failure at an empty seat.
    func uploadConverse(
        backend: RemoteAgentBackend,
        // The TRUE gateway identity (built-in OR custom). `backend` is the
        // `.openclaw` status-map carrier for customs, so it can't key the pin;
        // `ref` rides the recovery metadata so the trust delegate resolves the
        // correct per-ref pin. REQUIRED (no default) — compiler-forces the
        // caller to pass it.
        ref: RemoteAgentRef,
        url: URL,
        token: String,
        authScheme: RemoteAgentAuthScheme = .bearer,
        model: String?,
        priorTurns: [ConverseRequest.Message],
        // The assembler's count of what those prior turns actually carry inline
        // on this request (images, extracted text-file blocks), for the ledger's
        // attachment measurement. A dispatch-time fact the uploader cannot
        // recompute — a spliced text block is indistinguishable from ordinary
        // text once assembled. Nil (a caller that predates the shape) records
        // the pair as zero rather than failing the send: measurement never
        // blocks a turn.
        priorTurnShape: ConverseRequest.PriorTurnShape? = nil,
        newUserText: String,
        conversationID: UUID,
        // The user `Message.id` of THIS turn, when the caller threads it
        // (`CarPlayRecordingService.startConverseHop` append site). Rides the
        // recovery metadata so the delegate flips the EXACT turn's status —
        // the conversation-wide flip aliases a concurrent in-app sibling turn.
        // Optional + defaulted → source-compatible; nil falls back wide.
        userMessageID: UUID? = nil,
        // Non-nil when the driver enabled early speech for this gateway.
        // Never start a foreground request without an exact recovery marker.
        streamAttemptID: UUID? = nil,
        // Stable one-way identity of THIS turn's exact READY file lane,
        // captured by the caller. Non-nil is the precondition for the per-turn
        // outbox-location line and rides recovery metadata so a later capable
        // device probes only that physical lane; nil never guesses a replacement.
        fileTransferLaneID: String?,
        // The folder this turn names for its reply's files, minted and witnessed
        // absent by the caller (`CarPlayRecordingService`, which holds the whole
        // snapshot — this uploader sees only the lane's opaque identity, and can
        // therefore neither assert absence nor read the folder capability). Nil
        // = no box, so no line and no automatic delivery for this turn.
        outboxKey: String?,
        turnToken: UInt64
    ) async throws {
        await ProSubscriptionStore.shared.awaitInitialAccess()
        guard await SettingsManager.shared.isRemoteAgentActive(ref) else {
            throw AppError.invalidRequest(message: GatewayActivationState.inactiveMessage)
        }
        let endpoint = url.appending(path: "v1/chat/completions")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = Constants.remoteAgentConverseRequestTimeout
        // `.bearer` sets the header; `.none` (keyless) omits it.
        authScheme.apply(to: &request, token: token)
        let streaming = streamAttemptID != nil && userMessageID != nil
        request.setValue(streaming ? "text/event-stream, application/json" : "application/json",
                         forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // `model` is threaded for customs (built-ins pass nil → the `"model"`
        // key is OMITTED from JSON, byte-identical to today's wire). CarPlay is
        // a SPOKEN surface (`surface: .spoken`) — the reply is heard aloud in
        // the car — so the newest turn carries the spoken-summary clause; when
        // the bound gateway also has a ready file lane AND this turn holds a
        // box, the location line rides first (location → spoken).
        let body = ConverseRequest(
            messages: RemoteAgentClient.assembleMessages(
                priorTurns: priorTurns,
                newUserText: newUserText,
                fileServerReady: fileTransferLaneID != nil,
                outboxKey: outboxKey,
                surface: .spoken
            ),
            stream: streaming,
            model: model,
            gateway: ref
        )
        let bodyData = try JSONEncoder().encode(body)

        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("conduck-carplay-converse-body-\(UUID().uuidString).json")
        try bodyData.write(to: bodyURL, options: [.atomic])

        // The ledger's CANDIDATE attempt id and this dispatch's deterministic
        // reply id. Both are minted before the metadata is encoded because both
        // have to ride it across a process kill: the attempt id so a relaunched
        // delegate closes the row this call opened, the reply id so the store
        // can recognise and refuse a second insert of the same reply — a
        // guarantee that owes the ledger nothing and holds even when no attempt
        // was ever stored.
        let attemptID = UUID()
        let agentMessageID = UUID()

        func encodedMetadata(stamping attemptID: UUID?) -> String? {
            try? RemoteAgentBackgroundMetadata(
                bodyPath: bodyURL.path,
                conversationID: conversationID.uuidString,
                backendRawValue: backend.rawValue,
                refRawValue: ref.rawString,
                userMessageID: userMessageID,
                // Dispatch-time fact for the failure classification (the
                // delegate classifies long after `priorTurns` is gone).
                requestHadHistoryImages: ConverseRequest.containsImageParts(priorTurns),
                fileTransferLaneID: fileTransferLaneID,
                // The folder named on the wire above, carried so a reply landing
                // after a relaunch still knows where this turn's files were invited.
                outputBoxKey: outboxKey,
                attemptID: attemptID,
                agentMessageID: agentMessageID
            ).encodedString()
        }

        // BOTH variants encoded HERE, before the first await. Nothing fallible
        // may remain between a successful ledger insert and `task.resume()`, or
        // a local encode failure would leave a recorded `inFlight` attempt for a
        // turn that never dispatched — measurement inventing usage the driver
        // never spent. The attempt-bearing variant is built only when the exact
        // user turn is known: a legacy nil `userMessageID` opens no row and
        // lands the way it always did.
        let attemptMetadata = userMessageID == nil ? nil : encodedMetadata(stamping: attemptID)
        let plainMetadata = encodedMetadata(stamping: nil)
        guard attemptMetadata != nil || plainMetadata != nil else {
            try? FileManager.default.removeItem(at: bodyURL)
            throw AppError.remoteAgentInvalidResponse
        }

        // Open the attempt. Best-effort by contract: nil means nothing was
        // stored, and the turn dispatches anyway carrying the id-less variant.
        var opened: GatewayAttemptContext?
        if let userMessageID, attemptMetadata != nil {
            opened = await self.store.beginGatewayAttempt(
                draft: GatewayAttemptDraft(
                    attemptID: attemptID,
                    conversationID: conversationID,
                    userMessageID: userMessageID,
                    // The configured SLOT, never the endpoint behind it.
                    gatewayRef: ref.rawString,
                    origin: .carPlay,
                    // The head unit has no keyboard; every CarPlay turn is spoken.
                    inputMode: .voice,
                    requestedModel: model,
                    // The DEVICE that executed this dispatch, which for CarPlay is
                    // always the phone driving the head unit — the CarPlay bucket
                    // is derived from `origin` at read time, never stamped here, so
                    // a device breakdown still counts the hardware that sent it.
                    deviceClass: "iphone",
                    // Structurally zero: the head unit offers no attachment
                    // affordance, so a CarPlay turn carries text only. Explicit 0
                    // (not nil) — this row IS measured, and it measured none.
                    currentTurnInlineImageCount: 0,
                    priorTurnInlineImageCount: priorTurnShape?.inlineImageCount ?? 0,
                    currentTurnInlineTextFileCount: 0,
                    priorTurnInlineTextFileCount: priorTurnShape?.inlineTextFileCount ?? 0
                )
            )
        }

        // Select the variant matching what was actually stored. The final
        // fallback stamps an id whose row does not exist, which the landing
        // treats as the measurement no-op it is.
        guard let metadataString = (opened != nil ? attemptMetadata : nil)
            ?? plainMetadata ?? attemptMetadata else {
            try? FileManager.default.removeItem(at: bodyURL)
            throw AppError.remoteAgentInvalidResponse
        }

        guard await resumeUnlessCancelled(
            request: request, metadata: metadataString, bodyURL: bodyURL,
            conversationID: conversationID, turnToken: turnToken,
            userMessageID: userMessageID, streamAttemptID: streamAttemptID
        ) else {
            try? FileManager.default.removeItem(at: bodyURL)
            // Terminalize what was inserted rather than leaving it open: this
            // device KNOWS the turn was cancelled, which is exactly the case
            // where a stored terminal beats a derived one. No task will ever
            // report this attempt, so nothing else would close it.
            if opened != nil {
                await self.store.terminalizeGatewayAttempt(
                    TerminalAttemptObservation(
                        attemptID: attemptID,
                        completedAt: Date(),
                        outcome: .cancelled
                    )
                )
            }
            // Same Message UX as the delegate's live-cancel arm: `failed` is the
            // honest terminal (there is no `cancelled` send state) and it is
            // what puts the Retry chip in the iPhone thread. NO failure
            // notification — the driver did this on purpose.
            if let userMessageID {
                await self.store.markPendingUserTurn(messageID: userMessageID, to: "failed")
            }
            throw CancellationError()
        }
    }

    /// The driver ends the session on the main actor. Check, register and
    /// resume in the same actor turn so End cannot miss the short interval
    /// between the last check and the task becoming cancellable.
    @MainActor
    private func resumeUnlessCancelled(
        request: URLRequest, metadata: String, bodyURL: URL, conversationID: UUID,
        turnToken: UInt64, userMessageID: UUID?, streamAttemptID: UUID?
    ) -> Bool {
        let cancelledBeforeDispatch = consumeDispatchCancelMark(turnToken: turnToken)
        if cancelledBeforeDispatch { return false }
        let lease: StreamLease?
        if let userMessageID, let streamAttemptID {
            lease = StreamLease(messageID: userMessageID, attemptID: streamAttemptID)
        } else {
            lease = nil
        }
        let transport = lease == nil ? session : liveSession()
        let task = transport.uploadTask(with: request, fromFile: bodyURL)
        task.taskDescription = metadata
        let id = TaskKey(transport, task)
        let entry = InFlightTurn(task: task, lease: lease, conversationID: conversationID, turnToken: turnToken)
        stateLock.withLock {
            inFlight[id] = entry
            bodyURLs[id] = bodyURL
        }
        task.resume()
        return true
    }

    // MARK: - Cancellation

    /// Deposit the pending-dispatch cancel claim for `turnToken`, dropping the
    /// marks it supersedes.
    ///
    /// Pure and static, like `cancellationOutcome`, because the rule it encodes
    /// spans two CarPlay sessions and a scene teardown — none of which a test
    /// can stage, and all of which a stale mark outlives.
    /// `outstanding` names the tokens whose pre-dispatch attempt has not exited
    /// yet; their marks are never eviction candidates. No default — a caller
    /// that forgets it is the defect this parameter exists to stop.
    static func markCancelClaim(
        in marks: inout Set<UInt64>,
        turnToken: UInt64,
        outstanding: Set<UInt64>
    ) {
        marks.insert(turnToken)
        trimCancelClaims(&marks, outstanding: outstanding)
    }

    /// Consume the claim for `turnToken` — the pre-dispatch recheck. Returns
    /// whether THIS turn was cancelled, and touches NO OTHER TURN'S MARK.
    ///
    /// Pruning the lower marks here read token order as proof that an older
    /// turn had terminated, and it is not: turns overlap across the suspensions
    /// between the mint and the dispatch, so the pruned claim was often the one
    /// still standing in front of an abandoned upload. Retention is bounded by
    /// `cancelClaimCeiling` instead — by age, which says nothing about
    /// liveness, rather than by a newer turn's token, which pretended to.
    static func consumeCancelClaim(from marks: inout Set<UInt64>, turnToken: UInt64) -> Bool {
        marks.remove(turnToken) != nil
    }

    /// How many pending-dispatch cancel claims are retained at once.
    ///
    /// A claim is cleared by the turn it names — its recheck consumes it, or
    /// its completion `defer` does — so the only leftovers are turns that never
    /// reach either (a hop that returned above `uploadConverse`, or an
    /// `endSession` marking a turn that had already completed). At most a
    /// couple of dispatch attempts can be suspended together, so this is many
    /// times the live population and exists only to stop leftovers accumulating
    /// for the life of the process.
    static let cancelClaimCeiling = 32

    /// Drop the OLDEST ORPHANED marks once the retention ceiling is passed.
    ///
    /// Two rules, and the order between them is the whole point. A mark whose
    /// token is still `outstanding` — its hop has not exited, so it can still
    /// reach the pre-dispatch recheck — is NOT a candidate at any count: age is
    /// evidence about orphanhood, and here we have the fact itself. Among what
    /// is left, tokens are monotonic process-wide, so the lowest token is the
    /// oldest claim and goes first.
    ///
    /// The ceiling is therefore a bound on ORPHANS, not on the set: a drive
    /// with more than `cancelClaimCeiling` simultaneously suspended dispatches
    /// keeps every one of their marks and the set exceeds the ceiling. That is
    /// the correct trade — the alternative is dropping a live claim — and it
    /// cannot run away, because each outstanding token is released by the
    /// `defer` on the hop that minted it.
    static func trimCancelClaims(_ marks: inout Set<UInt64>, outstanding: Set<UInt64>) {
        guard marks.count > cancelClaimCeiling else { return }
        var evictable = marks.subtracting(outstanding).sorted()
        var excess = marks.count - cancelClaimCeiling
        while excess > 0, !evictable.isEmpty {
            marks.remove(evictable.removeFirst())
            excess -= 1
        }
    }

    /// Register `turnToken` as an OUTSTANDING pre-dispatch attempt: from here
    /// until `endPendingDispatch`, its cancel claim cannot be evicted by the
    /// retention ceiling. Called at the mint, which is the earliest instant the
    /// token can be marked — `endSession` can cancel a turn the moment it
    /// exists, several suspensions above `uploadConverse`.
    func beginPendingDispatch(turnToken: UInt64) {
        guard turnToken != 0 else { return }
        stateLock.lock()
        outstandingDispatchTokens.insert(turnToken)
        stateLock.unlock()
    }

    /// The attempt for `turnToken` has exited — dispatched, refused, or thrown.
    /// Its mark (if any) is now a leftover and becomes an eviction candidate
    /// again. Unconditional on the caller's side (a `defer`), because "the hop
    /// returned" is the only fact that makes the token orphaned.
    func endPendingDispatch(turnToken: UInt64) {
        guard turnToken != 0 else { return }
        stateLock.lock()
        outstandingDispatchTokens.remove(turnToken)
        stateLock.unlock()
    }

    /// THE PRE-DISPATCH CONSUMER: whether this turn's cancel mark was standing,
    /// consumed in the asking. The one thing `uploadConverse` is allowed to do
    /// between the ledger insert and `task.resume()`, and the reason that insert
    /// is safe to `await` — the driver's End can land while the store is
    /// working, or before this turn's upload was even entered (the token is
    /// minted several suspensions upstream), and either way no task may now be
    /// created.
    ///
    /// A NAMED method, and internal rather than private, for one reason:
    /// `uploadConverse` cannot be driven from the simulator suite (a background
    /// `URLSession`, a live gateway, a ledger insert), so a decision written
    /// inline there is asserted only by reading the source — and a body that
    /// consumes the mark and then answers `false` reads exactly like one that
    /// refuses the dispatch, while dispatching the turn the driver just ended.
    /// Named here, the guard EXECUTES it, on the same singleton production
    /// cancels deposit into.
    ///
    /// `turnToken == 0` is the sentinel for "this turn has no token yet"; it
    /// belongs to no turn, so it consumes nothing and refuses nothing.
    func consumeDispatchCancelMark(turnToken: UInt64) -> Bool {
        guard turnToken != 0 else { return false }
        stateLock.lock()
        defer { stateLock.unlock() }
        return Self.consumeCancelClaim(from: &pendingDispatchCancels, turnToken: turnToken)
    }

    #if DEBUG
    /// Whether a pending-dispatch cancel claim is currently retained for
    /// `turnToken`. READ-ONLY test seam, and the only way a test can assert
    /// that the PRODUCTION `cancel(turnToken:)` deposits its mark at all — the
    /// static helpers can be exercised on a local set, but a `cancel` that
    /// stopped calling them would pass every one of those.
    func hasPendingDispatchCancel(turnToken: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingDispatchCancels.contains(turnToken)
    }

    /// Drop all cancellation bookkeeping. Test hygiene only: this singleton
    /// outlives every test case, so a test that deposits marks has to leave the
    /// set as it found it.
    func resetDispatchCancellationState() {
        stateLock.lock()
        pendingDispatchCancels.removeAll()
        outstandingDispatchTokens.removeAll()
        stateLock.unlock()
    }
    #endif

    /// Cancel the in-flight CarPlay converse turn for `turnToken`, if any. The
    /// delegate sees `.cancelled` and drops the turn (no agent append, no TTS).
    /// Used by the recording service's End/Cancel terminal paths.
    ///
    /// Even a silent handoff marks a turn that has not reached
    /// `task.resume()` yet — still assembling, or awaiting the
    /// ledger insert — has no task to cancel, and returning early there let the
    /// dispatch go out after the driver had already ended the session. The mark
    /// is what `uploadConverse` rechecks; a turn that did dispatch has its mark
    /// cleared by the completion `defer`.
    ///
    /// No other turn's mark is disturbed — see `consumeCancelClaim`. Retention
    /// is bounded by `cancelClaimCeiling`, which drops the oldest ORPHANED
    /// claims: a token still registered in `outstandingDispatchTokens` is not a
    /// candidate, so no live claim is evicted however long the drive runs.
    @MainActor
    func cancel(turnToken: UInt64, keepDispatched: Bool = false) {
        stateLock.lock()
        let task = inFlight.values.first { $0.turnToken == turnToken }?.task
        // Maps must silence playback but leave an already dispatched POST
        // alone. A request still in preflight has not been sent and must
        // never start in the background after the driver left the scene.
        if keepDispatched, task != nil {
            stateLock.unlock()
            return
        }
        Self.markCancelClaim(
            in: &pendingDispatchCancels,
            turnToken: turnToken,
            outstanding: outstandingDispatchTokens
        )
        stateLock.unlock()
        task?.cancel()
    }
}

// MARK: - URLSession delegate

extension CarPlayConverseUploader: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = TaskKey(session, dataTask)
        stateLock.lock()
        // BOUNDED accumulate (mirrors `BackgroundRemoteAgent`): the body is
        // gateway-controlled and was appended with no ceiling, so a fabricated
        // answer grew until the OS jetsammed the app. Straggler chunks after the
        // cancel are dropped; the verdict is recorded BEFORE `cancel()` so
        // `didCompleteWithError` can tell it from the driver pressing End.
        if overCapTaskIDs.contains(id) {
            stateLock.unlock()
            return
        }
        if let entry = inFlight[id], entry.lease != nil, let response = dataTask.response,
           ConverseEventStream.accepts(response) {
            let stopped = pendingDispatchCancels.contains(entry.turnToken)
            stateLock.unlock()
            guard !stopped, eventStreams[id]?.receivedDone != true else { return }
            do {
                if let delta = try eventStreams[id, default: ConverseEventStream()].append(data) {
                    // Cap main-queue work even on hostile one-character events.
                    // Never skip a chunk and send its successors as a prefix.
                    speechBytes[id, default: 0] += delta.utf8.count
                    if speechBytes[id, default: 0] <= ReplySpeechSegmenter.earlyLimit {
                        forward(delta, turnToken: entry.turnToken)
                    }
                }
                // Do not wait for EOF on a keep-alive connection. The
                // completion callback still owns validation and the save.
                if eventStreams[id]?.receivedDone == true { dataTask.cancel() }
            } catch {
                stateLock.withLock { _ = overCapTaskIDs.insert(id) }
                eventStreams.removeValue(forKey: id)
                dataTask.cancel()
            }
            return
        }
        let buffered = responseBuffers[id]?.count ?? 0
        guard buffered + data.count <= Constants.maxBackgroundResponseBytes else {
            overCapTaskIDs.insert(id)
            responseBuffers[id] = Data()
            stateLock.unlock()
            dataTask.cancel()
            return
        }
        // Subscript-with-default `_modify` keeps the append in place; copying the
        // value out and back would make accumulation quadratic.
        responseBuffers[id, default: Data()].append(data)
        stateLock.unlock()
    }

    /// FIFO delivery. Independent tasks may reorder split words. The
    /// recording service also rejects late deltas after the final save.
    private func forward(_ delta: String, turnToken: UInt64) {
        DispatchQueue.main.async {
            self.activeService?.handleReplyDelta(delta, turnToken: turnToken)
        }
    }

    /// Foreground streams can veto redirects. Never forward a request to
    /// another origin. Background transfers still rely on task-level trust.
    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        Task { @MainActor in
            guard let source = response.url, let target = request.url,
                  RemoteAgentTrustEvaluator.sameOrigin(source, target),
                  EndpointURLPolicy.isAdmissible(target) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    /// TASK-level server-trust challenge handler — per-ref pinning for the
    /// CarPlay converse hop. Recovers the turn's
    /// `refRawValue` from `taskDescription` and resolves that ref's pinned SPKI
    /// fingerprint LIVE from the App Group, so a pin set / rotated after launch
    /// is always honoured and a cross-launch resume re-reads the durable pin.
    /// nil → default ATS. The pin is applied HOST-BLIND so a cross-host redirect
    /// must present the pinned key (rationale + honest limits on
    /// `converseTaskPin(for:metadata:)`). Mirrors
    /// `BackgroundRemoteAgent` + `STTClient+Background`. A session-level
    /// handler would take precedence, so only this task-level one exists.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let metadata = task.taskDescription.flatMap { try? RemoteAgentBackgroundMetadata.decode($0) }
        guard let pin = RemoteAgentTrustEvaluator.converseTaskPin(for: challenge, metadata: metadata) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let evaluator = RemoteAgentTrustEvaluator(pinnedFingerprintHex: pin)
        let taskID = TaskKey(session, task)
        evaluator.urlSession(session, didReceive: challenge) { disposition, credential in
            // Record the evaluator's OWN verdicts rather than inferring from the
            // disposition: a cancel here means "this device does not trust the
            // chain", "the pinned key did not match", or "the key cannot be
            // fingerprinted at all". Taken as ONE snapshot and noted BEFORE the
            // handler is forwarded, because URLSession then reports plain
            // `.cancelled` — indistinguishable from the driver pressing End.
            let signals = evaluator.attemptSignals
            if signals != .empty {
                self.stateLock.lock()
                self.trustSignalsByTaskID[taskID] = signals
                self.stateLock.unlock()
            }
            completionHandler(disposition, credential)
        }
    }

    /// The certificate verdict a completed converse task's transport `urlError`
    /// carries, or `nil` when it names no certificate (the caller then keeps its
    /// own cancel / unreachable handling). Pure over its inputs and `static`, so
    /// the one distinction a driver acts on differently is unit-testable without
    /// a live session.
    ///
    /// Routed through `RemoteAgentTrustEvaluator.classifyTransportError` — the ONE
    /// classifier every lane shares — with NO gate on the notes in front of it.
    /// That is what gives the lane its unpinned certificate arm: on the
    /// recommended unpinned posture (Tailscale Serve / Let's Encrypt) the trust
    /// handler default-handles the challenge and records no note, so gating on
    /// the notes sent `-1201…-1204` — the codes where the SYSTEM named the
    /// certificate — to the generic unreachable fallback, which tells the driver
    /// to check that a gateway that answered is running and invites a retry that
    /// cannot succeed. `BackgroundRemoteAgent.mapURLError`,
    /// `STTClient+Background`, `BackgroundFileTransfer.mapTransferError` and
    /// `WatchNetworkFailureCopy` all carry the same arm.
    ///
    /// The generic `-1200` and a bare `-999` still classify as `.unreachable` /
    /// `.cancelled` with neither note set, so a cold tunnel and the driver
    /// pressing End are untouched.
    static func certificateError(urlError: URLError,
                                 signals: RemoteAgentTrustEvaluator.AttemptTrustSignals) -> AppError? {
        switch RemoteAgentTrustEvaluator.classifyTransportError(urlError.code, signals: signals) {
        case .untrustedCert: return .remoteAgentCertUntrusted
        case .certMismatch: return .remoteAgentCertMismatch
        // Kept apart from `.certMismatch` on this lane too: the driver's screen
        // is the worst place to raise a false interception warning, and the
        // remedy differs. Reachable here because the registry stores the whole
        // snapshot — the loose-Bool form drops `pinComparisonUnsupported` and
        // this verdict silently becomes a mismatch.
        case .certKeyUnpinnable: return .remoteAgentCertKeyUnpinnable
        // NOT a certificate verdict, but it RETURNS THE ERROR rather than nil:
        // -1022 is terminal and names the address, and the lane's own fallback
        // arms would tell the driver to go and check a gateway that was never
        // contacted.
        case .blockedByATS: return .insecureConnectionBlocked
        // Returning nil hands the failure to this lane's own arms, which is
        // where the non-certificate transport classes get their copy.
        case .timeout, .unreachable, .notEstablished, .offline, .cancelled: return nil
        }
    }

    /// What the LEDGER records when a converse task completes as `.cancelled`.
    ///
    /// `liveClaimPresent` is this process's in-memory user-cancel claim — the
    /// live registry entry for the task. WITH it, a person stopped waiting, and
    /// `cancelled` is provable. WITHOUT it the task is force-quit debris coming
    /// back after a relaunch: nobody in this process cancelled anything, so the
    /// honest terminal is `unknown` — an authoritative callback that could not be
    /// classified. Calling that `cancelled` would credit a driver's intent to a
    /// crash; calling it `failed` would blame a gateway that may have answered.
    ///
    /// Only a BARE cancellation reaches here. A cancellation this delegate
    /// caused itself — a refused certificate, an over-cap body — is classified
    /// by the arms that run first and keeps its own failure code.
    ///
    /// Pure and static so the one rule the driver never sees is still testable
    /// without a session, a scene or a store.
    static func cancellationOutcome(liveClaimPresent: Bool) -> GatewayAttemptOutcome {
        liveClaimPresent ? .cancelled : .unknown
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Stamped FIRST, before any decode, classification or store hop, so the
        // elapsed time the ledger records measures the gateway hop and not the
        // landing work behind it.
        let completedAt = Date()
        let id = TaskKey(session, task)

        // Recover the metadata envelope (body path + conversationID + backend)
        // from `taskDescription` — survives a cross-launch process recycle.
        let metadata: RemoteAgentBackgroundMetadata? = task.taskDescription.flatMap {
            try? RemoteAgentBackgroundMetadata.decode($0)
        }

        // Cleanup mandate (load-bearing): delete the request-body temp
        // file on EVERY exit path — success / failure / cancel. Pull both the
        // tracked-registry URL and the metadata path so cleanup works even when
        // the in-memory entry was lost to a relaunch.
        defer {
            stateLock.lock()
            responseBuffers.removeValue(forKey: id)
            let bodyURL = bodyURLs.removeValue(forKey: id)
            // Clearing this turn's cancel mark belongs here rather than in
            // `cancel`: a mark placed on a LIVE task is consumed by nothing else
            // (only a pre-dispatch recheck consumes one), and this is the point
            // where that task is provably finished with.
            let finished = inFlight.removeValue(forKey: id)
            if let turnToken = finished?.turnToken {
                pendingDispatchCancels.remove(turnToken)
            }
            trustSignalsByTaskID.removeValue(forKey: id)
            overCapTaskIDs.remove(id)
            stateLock.unlock()
            if let lease = finished?.lease {
                session.finishTasksAndInvalidate()
                leasesAwaitingSave.append(lease)
                resumeDrainWaitersIfReady()
            }
            if let bodyURL {
                try? FileManager.default.removeItem(at: bodyURL)
            }
            if let bodyPath = metadata?.bodyPath {
                try? FileManager.default.removeItem(atPath: bodyPath)
            }
        }

        stateLock.lock()
        let entry = inFlight[id]
        let rawBody = responseBuffers[id] ?? Data()
        let stopRequested = entry.map { pendingDispatchCancels.contains($0.turnToken) } ?? false
        // Read (the `defer` above clears) every per-task delegate note. Each
        // records a reason THIS delegate cancelled the task, and all surface as
        // `.cancelled`, so they must be consulted before the End-vs-failure
        // disambiguation below. `.empty` means this task reached no verdict —
        // never a verdict inherited from some other task.
        let trustSignals = trustSignalsByTaskID[id] ?? .empty
        let responseOverCap = overCapTaskIDs.contains(id)
        stateLock.unlock()

        // A protocol close is local, not the driver's End. Only [DONE]
        // allows a local close. A terminal choice alone needs a clean EOF.
        // On interruption the provisional prefix never becomes a message.
        let streaming = entry?.lease != nil
        var error = error
        var streamError: AppError?
        let buffered: Data
        speechBytes.removeValue(forKey: id)
        if var events = eventStreams.removeValue(forKey: id) {
            if !stopRequested, events.endedBeforeClose(error) {
                error = nil
            }
            if events.interrupted(by: error) { streamError = .remoteAgentStreamInterrupted }
            do {
                buffered = try events.finish(cleanEOF: error == nil && !stopRequested)
            } catch let reason as AppError {
                buffered = Data()
                if streamError == nil { streamError = reason }
            } catch {
                buffered = Data()
                streamError = .remoteAgentInvalidResponse
            }
        } else {
            buffered = rawBody
        }
        if streaming, stopRequested { error = URLError(.cancelled) }

        // Resolve the status-map carrier backend from the stamped ref string. A
        // built-in ref maps to itself; a custom ref (or garbage) uses `.openclaw`
        // as the carrier — the status map is `.unified` for every ref, so the
        // carrier only matters for `statusMap.map(...)`, identical across all.
        let backend: RemoteAgentBackend = {
            if case .builtin(let b)? = metadata.flatMap({ RemoteAgentRef(rawString: $0.backendRawValue) }) {
                return b
            }
            return .openclaw
        }()
        let conversationID: UUID? = metadata.flatMap { UUID(uuidString: $0.conversationID) }
        // Exact user `Message.id` for per-message status flips; nil (old blobs
        // / caller not yet threading it) falls back to the conversation-wide
        // flip — which can alias a concurrent in-app sibling turn, hence the
        // exact path is preferred whenever available.
        let userMessageID: UUID? = metadata?.userMessageID
        // Exact dispatch-time file lane. Old in-flight metadata decodes nil and
        // intentionally gets no output-recovery work.
        let fileTransferLaneID = metadata?.fileTransferLaneID
        // The folder this dispatch named on the wire. Nil is UNKNOWN, never
        // EMPTY — an old blob, or a turn that never named one.
        let outputBoxKey = metadata?.outputBoxKey
        let turnToken = entry?.turnToken
        // The attempt row this dispatch opened, and the reply identity it
        // minted. Both nil for a task enqueued before either field existed, and
        // for a dispatch whose begin stored nothing — those land exactly as they
        // always did, and neither fabricates a row after the fact.
        let attemptID = metadata?.attemptID
        let agentMessageID = metadata?.agentMessageID

        // What the body reported, read ONCE and independently of the reply
        // decode, on non-2xx bodies as well: a gateway can bill for work it then
        // failed to return, so a failed turn's usage is exactly as real as a
        // successful one's. Never throws, never logs, and keeps only bounded
        // scanned values.
        let reportedMetadata = GatewayResponseMetadata.parse(buffered)

        /// This landing's terminal observation. Content-free: an outcome, the
        /// instant stamped at the top of this callback, Conduck's OWN error code
        /// on a classified failure, and whatever the body reported.
        func observation(
            _ outcome: GatewayAttemptOutcome,
            appErrorCode: Int? = nil
        ) -> TerminalAttemptObservation {
            TerminalAttemptObservation(
                attemptID: attemptID,
                completedAt: completedAt,
                outcome: outcome,
                appErrorCode: appErrorCode,
                metadata: reportedMetadata
            )
        }

        if responseOverCap && !stopRequested {
            routeError(.remoteAgentInvalidResponse, conversationID: conversationID, userMessageID: userMessageID, turnToken: turnToken,
                       attemptID: attemptID, completedAt: completedAt, reportedMetadata: reportedMetadata)
            return
        }
        // --- Transport error path ---
        if let error {
            // A certificate verdict — OUR refusal (an untrusted chain or a
            // pinned-key mismatch, carried by the per-task notes) or the SYSTEM
            // naming the certificate on an unpinned lane. Both classes stay APART
            // even here, where neither is fixable from the car: the driver hears
            // which problem to go fix, not a guess. `nil` for everything else, so
            // the cancel handling and the generic fallback below are unchanged.
            if let urlError = error as? URLError,
               let certError = Self.certificateError(urlError: urlError, signals: trustSignals) {
                // A trust / redirect / size-limit cancellation keeps its
                // CLASSIFIED failure and never becomes a user cancellation —
                // these arms return before the `.cancelled` disambiguation
                // below precisely so the ledger records what happened rather
                // than that the task stopped.
                routeError(certError, conversationID: conversationID, userMessageID: userMessageID, turnToken: turnToken,
                           attemptID: attemptID, completedAt: completedAt, reportedMetadata: reportedMetadata)
                return
            }
            if let urlError = error as? URLError, urlError.code == .cancelled,
               !streaming || stopRequested {
                // What the LEDGER records for this cancellation — one rule, read
                // once, so the two Message-UX arms below cannot drift apart on
                // it. The live registry entry is this process's user-cancel
                // claim; without it nothing here can tell a driver's End from a
                // force-quit's debris.
                let cancelOutcome = Self.cancellationOutcome(liveClaimPresent: entry != nil)
                if entry == nil {
                    // Post-kill resurrect: after a force-quit, background tasks
                    // come back as `.cancelled` with no in-memory entry (the
                    // registry died with the old process). Nobody cancelled
                    // this turn — treating it as a cancel left the user turn
                    // stuck at "sending" forever. Flip it to `failed` (Retry
                    // chip in the iOS thread) + post the failure notification
                    // (`error: nil` → the generic "wasn't delivered" copy).
                    //
                    // THE ATTEMPT, HOWEVER, IS NOT `cancelled`. The claim that
                    // would prove a user cancellation died with the old process,
                    // so the honest stored terminal is `unknown` — an
                    // authoritative callback that could not be classified.
                    // Recording `cancelled` here would attribute the driver's
                    // intent to a force-quit, and recording `failed` would blame
                    // a gateway that may well have answered. The Message stays
                    // `failed` + notified either way, because the user needs the
                    // Retry chip regardless of what the ledger can prove.
                    if attemptID != nil || conversationID != nil {
                        // Built OUT HERE, not inside the task: the observation is
                        // a value, and handing the task a value keeps every
                        // capture crossing the boundary a `Sendable` one.
                        let attempt = observation(cancelOutcome)
                        beginPersistenceWork()
                        Task {
                            await self.store.terminalizeGatewayAttempt(attempt)
                            if let cid = conversationID {
                                if let mid = userMessageID {
                                    await self.store.markPendingUserTurn(messageID: mid, to: "failed")
                                } else {
                                    await self.store.markPendingUserTurns(conversationID: cid, to: "failed")
                                }
                                await Self.postFailureNotification(conversationID: cid, error: nil)
                            }
                            self.endPersistenceWork()
                        }
                    }
                    return
                }
                // LIVE in-process cancel (End/Cancel mid-think — a common
                // driver action) or session teardown. The turn stays in the
                // store, but leaving it at `sending` stranded an eternal
                // spinner in the iPhone thread (mirrors the iOS in-app cancel,
                // which also flips now): mark it `failed` — the honest
                // terminal; the Retry chip lets the user re-send. NO failure
                // notification (user-initiated, not a failure event).
                //
                // The live entry IS the in-memory user-cancel claim, so the
                // attempt records `cancelled` — the one cancellation this
                // process can actually prove. It does NOT claim the gateway did
                // no work or billed nothing; it says a person stopped waiting.
                if attemptID != nil || conversationID != nil {
                    let attempt = observation(cancelOutcome)
                    beginPersistenceWork()
                    Task {
                        await self.store.terminalizeGatewayAttempt(attempt)
                        if let cid = conversationID {
                            if let mid = userMessageID {
                                await self.store.markPendingUserTurn(messageID: mid, to: "failed")
                            } else {
                                await self.store.markPendingUserTurns(conversationID: cid, to: "failed")
                            }
                        }
                        self.endPersistenceWork()
                    }
                }
                return
            }
            // Same transport taxonomy as the other three lanes. A blanket
            // `.remoteAgentUnreachable` here erased the distinction the taxonomy
            // exists for: a refused connection or a dead hostname never opened a
            // connection (73), and airplane mode is the device's own fault (3) —
            // neither is "your gateway answered badly", which is what 19's copy
            // invites the driver to go investigate. The certificate and cancel
            // arms above already returned, so this only ever sees what they left.
            // A peer can reset an open stream with a bare cancellation.
            // No local Stop means this is an interruption, never a silent End.
            let transportError: AppError
            if case .remoteAgentStreamInterrupted? = streamError {
                transportError = .remoteAgentStreamInterrupted
            } else {
                transportError = (error as? URLError).map(BackgroundRemoteAgent.mapURLError) ?? .remoteAgentUnreachable
            }
            routeError(transportError, conversationID: conversationID, userMessageID: userMessageID, turnToken: turnToken,
                       attemptID: attemptID, completedAt: completedAt, reportedMetadata: reportedMetadata)
            return
        }

        if let streamError {
            routeError(streamError, conversationID: conversationID, userMessageID: userMessageID, turnToken: turnToken,
                       attemptID: attemptID, completedAt: completedAt, reportedMetadata: reportedMetadata)
            return
        }

        // --- HTTP status mapping ---
        guard let http = task.response as? HTTPURLResponse else {
            routeError(.remoteAgentInvalidResponse, conversationID: conversationID, userMessageID: userMessageID, turnToken: turnToken,
                       attemptID: attemptID, completedAt: completedAt, reportedMetadata: reportedMetadata)
            return
        }
        // Body-aware mapping FIRST (parity with `RemoteAgentClient.decodeReply`
        // and the `BackgroundRemoteAgent` delegate — this uploader was the one
        // transport that skipped it, so a coded `image_unsupported` in the car
        // degraded to a generic 400): a structured adapter wire code or a
        // body-named 400/404/413 classifies exactly; the status map never sees
        // the body.
        if let classified = RemoteAgentClient.classifyBodyError(status: http.statusCode, body: buffered, streaming: streaming) {
            #if DEBUG
            print("[CarPlay] Converse body-classified: HTTP \(http.statusCode)")
            #endif
            routeError(
                classified.appError,
                conversationID: conversationID,
                userMessageID: userMessageID,
                turnToken: turnToken,
                wireCode: classified.wireCode,
                hadHistoryImages: metadata?.requestHadHistoryImages,
                attemptID: attemptID,
                completedAt: completedAt,
                reportedMetadata: reportedMetadata
            )
            return
        }
        if let mapped = backend.statusMap.map(http.statusCode) {
            #if DEBUG
            print("[CarPlay] Converse non-2xx: HTTP \(http.statusCode)")
            #endif
            routeError(mapped, conversationID: conversationID, userMessageID: userMessageID, turnToken: turnToken,
                       attemptID: attemptID, completedAt: completedAt, reportedMetadata: reportedMetadata)
            return
        }

        // --- 2xx — decode reply ---
        let reply: String
        do {
            let decoded = try JSONDecoder().decode(ConverseResponse.self, from: buffered)
            guard let content = decoded.firstReplyContent else {
                throw AppError.remoteAgentInvalidResponse
            }
            reply = content
        } catch {
            routeError(.remoteAgentInvalidResponse, conversationID: conversationID, userMessageID: userMessageID, turnToken: turnToken,
                       attemptID: attemptID, completedAt: completedAt, reportedMetadata: reportedMetadata)
            return
        }

        // Need a real conversation to land the reply in. A nil conversationID
        // means the metadata decode failed (pathological); there is no coherent
        // thread to append to, so route a soft error.
        guard let cid = conversationID else {
            routeError(.remoteAgentUnreachable, conversationID: nil, userMessageID: nil, turnToken: turnToken,
                       attemptID: attemptID, completedAt: completedAt, reportedMetadata: reportedMetadata)
            return
        }

        // Persist the agent reply ONCE (single owner = this delegate), then
        // route to speak-or-sync. Runs even for headless relaunches. CarPlay
        // never touches the shared quick-capture pointer (implicit-only; the
        // session's continuation rides the service's in-memory
        // `sessionConversationID`, and the next turn reads that live var).
        // Counted as persistence work so `handleBackgroundEvents()` holds the
        // `.backgroundTask` closure open until the append lands (returning
        // earlier raced a suspend/kill against the reply write).
        let attempt = observation(.succeeded)
        beginPersistenceWork()
        Task {
            // The landed reply's own tail stamp (`MessageRecord.createdAt` ==
            // the `lastActivityAt` the append wrote) — the heard-marker stamps
            // `lastViewedAt` with exactly this, so a NEWER tail arriving while
            // the multi-second TTS plays stays strictly unread.
            let replyStamp: Date?
            do {
                if let userMessageID {
                    // ONE save: the reply, the exact user turn's flip to `sent`,
                    // and the attempt's terminal. The reply id comes from the
                    // dispatch's own metadata, so a duplicate callback — a
                    // relaunched process replaying this completion — finds the
                    // reply it would have written and returns it instead of
                    // inserting a second one. A landing whose metadata predates
                    // that field mints a fresh id and keeps the older behaviour.
                    let landed = try await self.store.completeAgentTurn(
                        userMessageID: userMessageID,
                        userStatus: "sent",
                        agentText: reply,
                        conversationID: cid,
                        sourceDevice: "carplay",
                        agentMessageID: agentMessageID ?? UUID(),
                        outputScanLaneID: fileTransferLaneID,
                        outputBoxKey: outputBoxKey,
                        attempt: attempt
                    )
                    replyStamp = landed.createdAt
                } else {
                    // Backward-compatible landing for a pre-upgrade in-flight
                    // task. Its owner lane cannot be proven, so append without
                    // an output marker and use the legacy broad status flip.
                    // Such a task carries no attempt id either, so the
                    // terminalization below is a no-op — it stays for the
                    // pathological blob that somehow carries one.
                    let landed = try await self.store.appendMessage(
                        role: "agent",
                        text: reply,
                        conversationID: cid,
                        sourceDevice: "carplay"
                    )
                    replyStamp = landed.createdAt
                    await self.store.markPendingUserTurns(
                        conversationID: cid,
                        to: "sent"
                    )
                    await self.store.terminalizeGatewayAttempt(attempt)
                }
            } catch {
                // The store declined to land this reply. Three shapes, one
                // response — don't claim success, don't speak:
                //   - `conversationNotFound` / a save failure: the thread went
                //     away mid-flight (deleted on another device).
                //   - `userMessageNotFound`: this correlated landing's exact
                //     user turn is gone, and a reply with no question is worse
                //     than a missing one.
                //   - `attemptAlreadyTerminal`: a duplicate or late callback for
                //     a turn already concluded — benign by construction, and
                //     nothing is recreated.
                // The attempt row is deliberately left as it stands in all
                // three: the store owns that transition, and a row still open
                // reads as unconfirmed rather than being closed on a guess.
                #if DEBUG
                print("[CarPlay] Converse reply append failed — dropping")
                #endif
                // Still settle a live session. Without the callback the car
                // stays in Thinking with its audio route held indefinitely.
                replyStamp = nil
            }
            // Only a saved reply may finish playback and mark the turn
            // heard. Failure also terminates any speech already in progress.
            await MainActor.run {
                self.activeService?.handleBackgroundReply(
                    reply,
                    conversationID: cid,
                    turnToken: turnToken,
                    replyStamp: replyStamp
                )
            }
            self.endPersistenceWork()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // Runs on the delegate queue (`queue`). Resume the `.backgroundTask`
        // waiters once persistence work (if any) also completes — see
        // `handleBackgroundEvents`.
        didFinishBackgroundEvents = true
        resumeDrainWaitersIfReady()
    }

    // MARK: - Error routing

    /// Route a converse error: flip the user turn to `failed` (Retry chip in
    /// the iOS thread), then hand the error to the live recording service so
    /// it can speak an error TTS + end the session — ONLY when foreground +
    /// matching (the service applies that guard). When NO live service exists
    /// (scene backgrounded / disconnected) the failure is NOT surfaced via a
    /// local notification (plan D5 #4 — the after-disconnect failure
    /// notification was cut as noise): the durable `failed` turn persists in
    /// the thread (Retry chip on next open), and connected-state failures are
    /// already spoken via TTS through `handleBackgroundError`. Called on the
    /// delegate queue (`queue`) — required for the persistence counter.
    ///
    /// The three trailing parameters are the attempt terminalization, and they
    /// carry NO defaults on purpose: every caller is a landing branch in the
    /// delegate above, and a default would let a new branch silently record the
    /// wrong instant or drop the gateway's reported usage. The failure code is
    /// derived from `error` HERE rather than passed, so a routed error and the
    /// code stored beside it cannot drift apart.
    private func routeError(
        _ error: AppError,
        conversationID: UUID?,
        userMessageID: UUID?,
        turnToken: UInt64?,
        wireCode: AdapterWireCode? = nil,
        hadHistoryImages: Bool? = nil,
        attemptID: UUID?,
        completedAt: Date,
        reportedMetadata: GatewayResponseMetadata
    ) {
        // Live-service PRESENCE only (a Bool) crosses executors here; the
        // service reference itself is read inside the MainActor hop below
        // (matches the pre-existing capture style).
        stateLock.lock()
        let hasLiveService = activeService != nil
        stateLock.unlock()

        let attempt = TerminalAttemptObservation(
            attemptID: attemptID,
            completedAt: completedAt,
            outcome: .failed,
            appErrorCode: error.errorCode,
            metadata: reportedMetadata
        )

        // The exact-message flip carries the terminalization into ITS save. The
        // two other shapes — a wide fallback flip, or no conversation at all —
        // have no such save to join, so measurement is written on its own rather
        // than left open for a turn this delegate just concluded.
        if conversationID != nil, let mid = userMessageID {
            beginPersistenceWork()
            Task {
                // The classification rides the same guarded flip, so a gateway
                // decline in the car explains itself when the user later opens
                // the thread on the phone.
                let classification = ConversationStore.TurnFailureClassification(
                    failureCode: error.errorCode,
                    wireCode: wireCode?.rawValue,
                    hadHistoryImages: hadHistoryImages
                )
                await self.store.failTurn(
                    messageID: mid, classification: classification, attempt: attempt
                )
                self.endPersistenceWork()
            }
        } else if let cid = conversationID {
            beginPersistenceWork()
            Task {
                // Wide fallback flip — an old blob that threaded no id. It
                // aliases a concurrent in-app sibling turn, which is why the
                // exact path above is preferred whenever available.
                // LOAD-BEARING: the failed turn is recorded to the store on
                // EVERY path (incl. `!hasLiveService`) so it survives for a
                // later Retry — only the notification side effect was removed.
                // The classification rides the same guarded flip, so a
                // gateway decline in the car explains itself when the user
                // later opens the thread on the phone.
                let classification = ConversationStore.TurnFailureClassification(
                    failureCode: error.errorCode,
                    wireCode: wireCode?.rawValue,
                    hadHistoryImages: hadHistoryImages
                )
                await self.store.failPendingUserTurns(conversationID: cid, classification: classification)
                await self.store.terminalizeGatewayAttempt(attempt)
                self.endPersistenceWork()
            }
        } else if attemptID != nil {
            // No thread to fail, but an attempt to close: this delegate is its
            // only owner, and nothing else will ever report it.
            beginPersistenceWork()
            Task {
                await self.store.terminalizeGatewayAttempt(attempt)
                self.endPersistenceWork()
            }
        }

        guard hasLiveService else { return }
        Task { @MainActor in
            self.activeService?.handleBackgroundError(error, turnToken: turnToken)
        }
    }

    // MARK: - Failure notification (post-kill resurrect path)

    /// Failure notification for the POST-KILL RESURRECT case only — a turn that
    /// came back as `.cancelled` with no in-memory entry after a force-quit
    /// (`didCompleteWithError`, `entry == nil`), where nobody cancelled it and
    /// there is no live service or TTS to surface the failure. (The ordinary
    /// after-disconnect failure path in `routeError` no longer notifies — plan
    /// D5 #4 cut.) Tap deep-links to the conversation to retry.
    ///
    /// DELEGATES to `BackgroundRemoteAgent.postFailureNotification` rather than
    /// re-deriving the same content: this was a byte-identical transcription of
    /// it, which is exactly how the two drifted into asserting the same wrong
    /// cause ("Couldn't reach your AI" on a certificate the server
    /// answered with). One copy, one title derivation, one privacy mapping — a
    /// wheel-lane failure and a phone-lane failure cannot say different things
    /// about the same error. The identifier is part of that shared contract
    /// (`remoteAgent.failure.` is what keeps a failure tap out of auto-speak).
    private static func postFailureNotification(conversationID: UUID, error: AppError?) async {
        await BackgroundRemoteAgent.postFailureNotification(conversationID: conversationID, error: error)
    }
}
#endif
