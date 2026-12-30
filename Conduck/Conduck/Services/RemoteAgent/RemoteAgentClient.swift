// SPDX-License-Identifier: Apache-2.0

// Conduck
// RemoteAgentClient.swift
//
// Foreground actor that issues the agent
// round-trip to the user's Personal AI gateway
// (`docs/ai-context/spec.md`). Every backend receives
// a STATELESS `POST /v1/chat/completions` carrying the FULL client-owned
// `messages[]` history. There is NO session header,
// NO `conversation` body field, NO per-backend dispatch.
//
// Pattern transferred from `STTClient.swift`:
//   - Actor singleton with `static let shared`.
//   - URLError → AppError mapping shape (`performRequest`).
//   - Per-call `Transport` injection — the client does NOT own its session.
//     Foreground call sites build one from `makePinnedForegroundSession(...)`
//     (ephemeral + converse timeouts + the `RemoteAgentTrustEvaluator`
//     delegate, so the user's per-ref cert pin and the cross-host-redirect
//     refusal apply on the LIVE send path, not just in Test Connection) and
//     hand the session and its evaluator across as ONE required value — see
//     `Transport` for why neither half may go missing.
//
// Out of scope for this foreground actor:
//   - Background URLSession upload (`ConverseUploadCoordinator`) — needs
//     the iOS capture intent as its first caller. The transfer is
//     ~1:1 from `STTClient+Background.swift`.
//   - Retry policy: there is NONE for the agent round-trip, by design.
//     `AppError.maxAttempts` is 1 for every `remoteAgent*` error and
//     `performRequest` maps ALL transport failures to those cases — the user
//     sees an explicit Try Again, never a silent re-spend of their own LLM
//     budget (never-silent-retry invariant).
//   - Store-derived history. The background coordinator supplies `priorTurns` assembled from the
//     `ConversationStore`; foreground callers pass prior turns directly.
//
// Privacy invariants (load-bearing — see docs/ai-context/spec.md):
//   - The bearer token is NEVER logged, printed, or surfaced in error
//     messages.
//   - When logging errors, redact the `Authorization` header and any
//     reply body content.

import Foundation
#if DEBUG
import os.log
#endif

// MARK: - Terminal carriers

/// A completed foreground turn: the reply the strict decoder accepted, whatever
/// the same bytes reported about the work behind it, and the instant those bytes
/// were in hand.
///
/// `completedAt` is stamped the moment the response returns, BEFORE any parsing
/// or persistence, so the elapsed time it closes measures the gateway hop and
/// not the landing that follows it. The caller carries it into the attempt's
/// terminal observation rather than re-reading the clock there, where a slow
/// store save would be charged to the gateway.
nonisolated struct RemoteAgentReply: Sendable {
    /// `choices[0].message.content` — exactly what the strict decoder returned.
    let text: String
    /// What the gateway said about the turn, or nil when it reported nothing
    /// this client could keep. Never gates the reply: metadata is observed
    /// beside the decode, never inside it.
    let metadata: GatewayResponseMetadata?
    let completedAt: Date
}

/// A foreground turn that ended in a failure the gateway is answerable for,
/// carrying the SAME facts a success carries.
///
/// WHY A CARRIER AND NOT A BARE `AppError`. A gateway can bill for work it then
/// failed to return — a 500 after the model ran, a truncation refused at the
/// envelope — so a failure's `usage` is exactly as real as a success's, and a
/// throw shape that admits only a taxonomy case discards it. The two halves that
/// already existed (`appError`, `wireCode`) are preserved verbatim so no failure
/// writer classifies differently than it did before this type existed;
/// `unwrappedAppError` and `TurnFailureClassification.init(from:)` both unwrap it
/// (`AdapterWireCode.swift`), which is what keeps that promise mechanical rather
/// than remembered.
///
/// A CANCELLATION IS NOT ONE OF THESE. `CancellationError` propagates out of
/// `send` unwrapped, because the callers' `catch is CancellationError` arms are
/// what distinguish a benign Stop from a gateway verdict — a cancel writes no
/// classification and keeps the turn retryable.
nonisolated struct RemoteAgentSendFailure: Error, Sendable {
    /// Byte-for-byte the `AppError` this failure threw before the carrier
    /// existed.
    let appError: AppError
    /// The adapter-contract wire code when the body carried one; nil when the
    /// classification came from the status map, the regex heuristics, or the
    /// transport.
    let wireCode: AdapterWireCode?
    /// What the error body reported, when there was a body at all. Nil for
    /// every pre-response failure — a timeout or a refused chain has no bytes to
    /// read, and inventing an empty observation there would count a turn the
    /// gateway never saw.
    let metadata: GatewayResponseMetadata?
    let completedAt: Date
}

extension RemoteAgentSendFailure: LocalizedError {
    /// Forward the mapped error's copy so a generic `error.localizedDescription`
    /// site shows the same string it would have shown for the bare `AppError` —
    /// never a type name. Same contract `ClassifiedRemoteAgentFailure` keeps.
    nonisolated var errorDescription: String? { appError.errorDescription }
    nonisolated var recoverySuggestion: String? { appError.recoverySuggestion }
}

/// Foreground client for the Personal AI gateway round-trip
/// (`POST /v1/chat/completions`).
actor RemoteAgentClient {
    typealias ReplyDelta = @MainActor @Sendable (String) -> Void

    // MARK: - Singleton

    static let shared = RemoteAgentClient()
    private let isGatewayActive: @Sendable (RemoteAgentRef) async -> Bool

    /// Tests inject an isolated access decision; production always checks the
    /// selected gateway on the platform's authoritative settings owner.
    init(isGatewayActive: @escaping @Sendable (RemoteAgentRef) async -> Bool = { ref in
        #if os(watchOS)
        return await MainActor.run { WatchSettingsReader.shared.isRemoteAgentActive(ref.rawString) }
        #else
        return await SettingsManager.shared.isRemoteAgentActive(ref)
        #endif
    }) {
        self.isGatewayActive = isGatewayActive
    }

    // MARK: - Transport (session + the evaluator that reads its verdict)

    /// The `URLSession` a send issues through, PAIRED with the trust evaluator
    /// installed on it. ONE required parameter, not two optional ones — that
    /// shape let a call site default to `URLSession.shared`, which cannot carry a
    /// delegate and so silently disabled BOTH the user's certificate pin and the
    /// cross-origin redirect refusal on a live send. A doc comment said exactly
    /// that; nothing enforced it, and "every caller is correct today" is not a
    /// property of an API.
    ///
    /// `.pinned(session:evaluator:)` is the only constructor a shipping build
    /// has, and it cannot be called without an evaluator. `.unevaluated` — a
    /// session with no verdict source, which is the honest description of a
    /// `MockURLProtocol` stub that raises no server-trust challenge — is fenced
    /// behind `#if DEBUG`, the same fence the other two trust seams use, so a
    /// Release or Archive build cannot COMPILE an unevaluated send at all.
    nonisolated struct Transport: Sendable {
        let session: URLSession
        let evaluator: RemoteAgentTrustEvaluator?

        private init(session: URLSession, evaluator: RemoteAgentTrustEvaluator?) {
            self.session = session
            self.evaluator = evaluator
        }

        /// The production shape: the pair `makePinnedForegroundSession` returns,
        /// carried across as a unit so the evaluator cannot be dropped in transit.
        static func pinned(
            session: URLSession,
            evaluator: RemoteAgentTrustEvaluator
        ) -> Transport {
            Transport(session: session, evaluator: evaluator)
        }

        #if DEBUG
        /// TEST-ONLY. A session with no evaluator: a mocked transport raises no
        /// server-trust challenge, so there is no verdict to read and `.empty` is
        /// the truthful snapshot. `#if DEBUG` IS the control — without it this is
        /// simply the old unsafe default wearing a name.
        static func unevaluated(session: URLSession) -> Transport {
            Transport(session: session, evaluator: nil)
        }
        #endif
    }

    // MARK: - Public API

    /// Issue a user turn to the configured gateway, sending the full
    /// client-owned conversation history. Returns the agent's reply
    /// (`choices[0].message.content`) with the turn's optional reported
    /// metadata and its completion instant. Throws `RemoteAgentSendFailure`
    /// carrying an `AppError` from the `.remoteAgent*` family on failure — or a
    /// bare `CancellationError`, which is deliberately NOT wrapped.
    ///
    /// - Parameters:
    ///   - backend: which gateway speaks. Selects the base URL + setup
    ///     recipe only — the request shape is identical for every backend.
    ///   - url: BASE URL of the gateway (the method appends
    ///     `/v1/chat/completions` internally — callers pass the URL the
    ///     user saved in Settings, not the full endpoint).
    ///   - token: bearer token written via Keychain at Settings save-time.
    ///     Never logged.
    ///   - priorTurns: the active conversation's prior turns (oldest →
    ///     newest), assembled from the conversation store. The background
    ///     coordinator supplies these from the store; foreground callers pass them directly.
    ///     The client applies the trim policy to this array before
    ///     sending — only the last `Constants.contextMaxTurns` turns cross
    ///     the wire (older dropped from the SENT array only; the store
    ///     keeps everything).
    ///   - newUserText: the user's new turn (already STT-decoded). Always
    ///     appended after the trimmed prior turns as a `role: "user"` message.
    ///   - transport: the session to issue through and the evaluator installed on
    ///     it, as one value with NO default — see `Transport` for why the two
    ///     travel together and why there is nothing to fall back to. Production
    ///     builds it from `makePinnedForegroundSession(pinnedFingerprintHex:)`.
    ///     The evaluator is read AFTER the awaited request so a pin rejection is
    ///     told apart from a benign cancel (URLSession surfaces BOTH as
    ///     `.cancelled`).
    /// - Returns: the agent's reply, its reported metadata, and the instant the
    ///   response bytes arrived.
    /// - Throws: `RemoteAgentSendFailure` wrapping an `AppError` — typically
    ///   `.remoteAgentAuthFailed`, `.remoteAgentServerError`,
    ///   `.remoteAgentInvalidResponse`, or a transport-mapped case — or
    ///   `CancellationError` for a genuine user cancel.
    func send(
        backend: RemoteAgentBackend,
        ref: RemoteAgentRef,
        url: URL,
        token: String,
        authScheme: RemoteAgentAuthScheme = .bearer,
        model: String? = nil,
        priorTurns: [ConverseRequest.Message] = [],
        newUserText: String,
        newUserImageDataURIs: [String] = [],
        newUserTextFileBlocks: [(filename: String, text: String)] = [],
        newUserServerFileRefs: [(originalName: String, storedKey: String)] = [],
        newUserImageFileRefs: [(storedKey: String, filename: String)] = [],
        newUserTextFileServerRefs: [(originalName: String, storedKey: String)] = [],
        // Count of this turn's server files whose bytes this dispatch cannot
        // reach (cross-lane clone) — see `assembleMessages`.
        newUserUnavailableFileCount: Int = 0,
        // True when the conversation's bound gateway has a READY file lane
        // (`fileTransferReadySnapshot != nil`) — the precondition for the
        // per-turn outbox-location line on the newest user turn. REQUIRED (no
        // default) so every foreground call site is compiler-forced to decide:
        // a silent default here would drop the line from exactly one dispatch
        // surface and resurrect the lost-output-file bug there.
        fileServerReady: Bool,
        // THE folder this dispatch names for its reply's files
        // (`OutboxKey.mint`), minted and — on a device holding the file-server
        // credential — witnessed ABSENT by the caller. Nil = no box, so no line
        // and no automatic delivery for this turn.
        //
        // MINTED BY THE CALLER, never here, for two reasons that both matter: a
        // RETRY has to mint a fresh box (reusing the failed dispatch's path lets
        // a late file from the abandoned attempt land as this turn's output),
        // and the SAME value has to reach the reply's persisted row, which only
        // the caller can arrange.
        //
        // THE `nil` DEFAULT IS NOT NEUTRAL. It exists for callers with no lane
        // at all (tests, an unconfigured ref). A surface that dispatches on a
        // READY lane and leaves this nil silently forfeits automatic file
        // delivery there, with nothing to see at the call site — so every
        // lane-capable dispatch surface passes a key, and one that does not is a
        // bug.
        outboxKey: String? = nil,
        // Optional per-turn review. Ordinary direct sends have no decision
        // to revalidate and follow the existing transport path.
        validateReviewedDestination: (@Sendable () async -> Bool)? = nil,
        transport: Transport,
        onReplyDelta: ReplyDelta? = nil
    ) async throws -> RemoteAgentReply {
        await ProSubscriptionStore.shared.awaitInitialAccess()
        guard await isGatewayActive(ref) else {
            throw AppError.invalidRequest(message: GatewayActivationState.inactiveMessage)
        }
        #if os(watchOS)
        let streaming = false
        #else
        let streaming = onReplyDelta != nil
        #endif
        let request = Self.buildRequest(
            ref: ref,
            url: url,
            token: token,
            authScheme: authScheme,
            model: model,
            priorTurns: priorTurns,
            newUserText: newUserText,
            newUserImageDataURIs: newUserImageDataURIs,
            newUserTextFileBlocks: newUserTextFileBlocks,
            newUserServerFileRefs: newUserServerFileRefs,
            newUserImageFileRefs: newUserImageFileRefs,
            newUserTextFileServerRefs: newUserTextFileServerRefs,
            newUserUnavailableFileCount: newUserUnavailableFileCount,
            fileServerReady: fileServerReady,
            outboxKey: outboxKey,
            streaming: streaming
        )

#if DEBUG
        // The SAME `outboxKey` the request was built from — never a second
        // mint. A fresh mint here would make the shape log describe a request
        // that was never issued, and would name a second folder nobody watches.
        let diagMessages = Self.assembleMessages(
            priorTurns: priorTurns,
            newUserText: newUserText,
            newUserImageDataURIs: newUserImageDataURIs,
            newUserTextFileBlocks: newUserTextFileBlocks,
            newUserServerFileRefs: newUserServerFileRefs,
            newUserImageFileRefs: newUserImageFileRefs,
            newUserTextFileServerRefs: newUserTextFileServerRefs,
            newUserUnavailableFileCount: newUserUnavailableFileCount,
            fileServerReady: fileServerReady,
            outboxKey: outboxKey
        )
        RemoteAgentDiagnostics.log.log("send(fg): \(RemoteAgentDiagnostics.shapeSummary(diagMessages, bodyBytes: request.httpBody?.count ?? 0), privacy: .public)")
        let diagStart = Date()
#endif

        // Both the ledger save and the access check can suspend after a
        // Coordinator decision. Treat a withdrawal as an unsent cancellation
        // so the caller closes its exact attempt and never retries elsewhere.
        if let validateReviewedDestination {
            guard await validateReviewedDestination(), !Task.isCancelled else { throw CancellationError() }
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.performRequest(
                request, transport: transport, onReplyDelta: onReplyDelta)
        } catch {
            // Stamped FIRST, before the log and before the carrier is built: the
            // hop ended when the transport gave up, not when this frame finished
            // describing it.
            let completedAt = Date()
#if DEBUG
            // The TRANSPORT half of the outcome log. Without it a foreground send
            // that never got a response left `send(fg)` with no counterpart at
            // all, and the only way to tell a timeout from a reset from a cancel
            // was to infer it from which copy the failed bubble rendered.
            //
            // Logged from the ORIGINAL error, before the wrap below, so the token
            // keeps reading the classification off the shape it was minted on.
            RemoteAgentDiagnostics.log.log("fail(fg): stage=transport elapsed=\(String(format: "%.1f", Date().timeIntervalSince(diagStart)), privacy: .public)s \(RemoteAgentDiagnostics.outcomeToken(for: error), privacy: .public)")
#endif
            // A cancel is not a gateway verdict and must not arrive as one: the
            // callers' `catch is CancellationError` arms flip the turn
            // status-only, write no classification, and close the attempt as
            // `cancelled`. Wrapping it here would route a Stop into the failure
            // writers instead.
            if error is CancellationError { throw error }
            // Pre-response: no body existed, so there is nothing the gateway
            // reported and nothing to preserve.
            throw RemoteAgentSendFailure(
                appError: error.unwrappedAppError ?? .remoteAgentUnreachable,
                wireCode: error.unwrappedWireCode,
                metadata: nil,
                completedAt: completedAt
            )
        }
        // The terminal instant for a turn that produced bytes — parsing and
        // persistence happen after it and are not the gateway's time.
        let completedAt = Date()
        // Observed BESIDE the strict decode, never inside it: a hostile `usage`
        // cannot sink a good reply, and a well-formed one cannot rescue a bad
        // one. Runs on error bodies too — a gateway can bill for work it failed
        // to return.
        let observed = GatewayResponseMetadata.parse(data)
        let metadata = observed.isEmpty ? nil : observed

#if DEBUG
        let diagHTTP = (response as? HTTPURLResponse)?.statusCode ?? -1
        // TRANSPORT-ONLY: `done(fg)` means bytes came back, NOT that the turn
        // succeeded. A 4xx/5xx, an unparseable body, or a wire-coded refusal all
        // log `done(fg)` and then a `fail(fg): stage=decode` below.
        RemoteAgentDiagnostics.log.log("done(fg): elapsed=\(String(format: "%.1f", Date().timeIntervalSince(diagStart)), privacy: .public)s http=\(diagHTTP, privacy: .public) respBytes=\(data.count, privacy: .public)")
#endif

        do {
            let text = try Self.decodeReply(data: data, response: response, backend: backend, streaming: streaming)
            return RemoteAgentReply(text: text, metadata: metadata, completedAt: completedAt)
        } catch {
#if DEBUG
            RemoteAgentDiagnostics.log.log("fail(fg): stage=decode http=\(diagHTTP, privacy: .public) \(RemoteAgentDiagnostics.outcomeToken(for: error), privacy: .public)")
#endif
            // The same bytes that failed the strict decode still described the
            // work: a 500 the model was already paid for, a refusal whose
            // envelope reported its own usage. The classification is carried
            // through untouched — `appError` is what this throw site has always
            // thrown, and `wireCode` is the code that classified it.
            throw RemoteAgentSendFailure(
                appError: error.unwrappedAppError ?? .remoteAgentUnreachable,
                wireCode: error.unwrappedWireCode,
                metadata: metadata,
                completedAt: completedAt
            )
        }
    }

    // MARK: - Private — context assembly (the single request-shaping point)

    /// Assemble the upstream `messages[]` from the active conversation's
    /// prior turns + the new user turn, applying the trim policy.
    ///
    /// **Trim policy:** include only the last `Constants.contextMaxTurns`
    /// prior turns in the SENT array; older turns are dropped from the wire
    /// only — the store keeps everything for display. The new user turn
    /// is always appended after the trimmed history. Images RIDE ALONG in the
    /// prior turns exactly like text (the `priorTurns` map already built
    /// `.parts` for image-bearing turns) and are bounded ONLY by this trim —
    /// there is no current-turn-only image rule (locked image-context
    /// decision; matches ChatGPT / Claude / Gemini retention).
    ///
    /// The new user turn's `Content` is built here: its text + any spliced
    /// fenced text-file blocks form the text body; when `newUserImageDataURIs`
    /// is non-empty the turn is `.parts([.text(spliced)] + image_url blocks)`,
    /// else a bare `.text(spliced)`.
    ///
    /// This is the only place conversation context is constructed; it is
    /// identical for every backend.
    static func assembleMessages(
        priorTurns: [ConverseRequest.Message],
        newUserText: String,
        newUserImageDataURIs: [String] = [],
        newUserTextFileBlocks: [(filename: String, text: String)] = [],
        newUserServerFileRefs: [(originalName: String, storedKey: String)] = [],
        newUserImageFileRefs: [(storedKey: String, filename: String)] = [],
        newUserTextFileServerRefs: [(originalName: String, storedKey: String)] = [],
        // Server-backed files attached to THIS turn whose bytes this dispatch
        // cannot reach — a cloned turn whose `storedKey`s were minted on another
        // file lane. `ConverseRequest.priorTurns` emits the honest
        // "not available in the current file-transfer lane" note for HISTORY,
        // but the newest turn is assembled here and is excluded from that pass,
        // so without this count the first dispatch after a cross-lane clone
        // would drop the file silently and let the model answer as if nothing
        // had been attached.
        //
        // DEFAULTED, unlike its `fileServerReady` sibling below — and the
        // difference is real, not laziness. `fileServerReady` is a property of
        // the GATEWAY, so every surface has an answer and a silent default hides
        // a wrong one. A detached reference can only be produced by RETRY over a
        // STORED row: every composing surface stages its files fresh against the
        // lane it is about to dispatch on (an un-uploadable file is blocked at
        // the composer as `.needsSetup`, never sent as a dangling reference), so
        // 0 is the truthful value there rather than an unexamined one. A future
        // surface that re-sends stored turns must pass this.
        newUserUnavailableFileCount: Int = 0,
        // READY file lane on the bound gateway → the precondition for the
        // per-turn outbox-location line on the NEWEST user turn. Defaulted
        // `false` for tests and any surface whose bound gateway has no ready
        // lane; every lane-capable dispatch surface (incl. CarPlay + Watch — a
        // capable device that later opens the thread renders a download chip
        // for the voice turn via the retroactive output-scan) passes it
        // truthfully.
        fileServerReady: Bool = false,
        // The folder this dispatch names for its reply's files. The line rides
        // ONLY when a ready lane and a key are BOTH present: without a lane
        // nothing can list the box, and without a key there is no box to name.
        // Rides on attachment-LESS turns too — "write me a report.md" with
        // nothing attached is the turn the reference splices can't cover.
        outboxKey: String? = nil,
        // The dispatch surface. `.spoken` (CarPlay + Watch) appends the
        // per-turn spoken-summary clause (`ConverseRequest.spokenSummaryInstruction`)
        // to the newest user turn AFTER the outbox-location line, telling the
        // agent to summarize spoken-friendly rather than recite file contents
        // aloud. Defaulted `.standard` so read-first surfaces (foreground
        // composer, ConverseIntent, background iOS) stay byte-identical.
        surface: ConverseRequest.Surface = .standard
    ) -> [ConverseRequest.Message] {
        // BELT AND BRACES, and deliberately kept. `ConverseRequest.priorTurns`
        // already cuts to this same cap (it has to — its inline-image window and
        // its part counts must describe the sent array), so for that caller this
        // is a no-op. It stays because `priorTurns` is not the only source of
        // this parameter: a caller handing over turns built any other way still
        // gets the trim policy enforced at the one place that shapes every
        // request.
        let cap = Constants.contextMaxTurns
        let trimmed = priorTurns.count > cap
            ? Array(priorTurns.suffix(cap))
            : priorTurns

        // Build the new user turn's text body: base → text-file fenced blocks →
        // non-image server-file refs line → image server-file refs line (the
        // dual-image "also saved as …" block) → dual-text disk-ref line (the
        // dual-text "also on disk for file-tools" block). Every splice runs AFTER
        // the text-file splice + BEFORE the image parts below; the dual-text-ref
        // splice is LAST in the text body so the assembled-text order reads
        // base → text-file fences → non-image server refs → image refs →
        // dual-text disk refs. The image_url parts (which the inline vision path
        // reads) are appended after the text part unchanged.
        var splicedText = ConverseRequest.spliceText(
            newUserText,
            textFileBlocks: newUserTextFileBlocks
        )
        splicedText = ConverseRequest.spliceServerFileRefs(
            splicedText,
            serverFiles: newUserServerFileRefs
        )
        splicedText = ConverseRequest.spliceImageServerRefs(
            splicedText,
            images: newUserImageFileRefs
        )
        splicedText = ConverseRequest.spliceTextFileServerRefs(
            splicedText,
            textFiles: newUserTextFileServerRefs
        )
        // AFTER every reference splice, BEFORE the per-turn instructions: the
        // note is a fact about this turn's attachments (same position it holds
        // in `ConverseRequest.priorTurns`), while the instructions below are
        // directives that stay last.
        splicedText = ConverseRequest.spliceFileUnavailableNote(
            splicedText,
            fileCount: newUserUnavailableFileCount
        )
        // LAST in the text body, and ONLY here — never in the splice helpers
        // (they also run on replayed prior turns AND on both roles, so a clause
        // there would duplicate across the whole resent history carrying the
        // stale paths of turns that are already finished). Order on the newest
        // turn: outbox location (when the lane is ready and this dispatch holds
        // a box) THEN the spoken clause (on a spoken surface) — so such a
        // spoken turn carries both, location first. The matrix:
        // notReady → neither location; ready+noBox → no location either (there
        // is nothing to name); ready+box → the location line.
        if fileServerReady, let outboxKey {
            splicedText = ConverseRequest.spliceOutboxLocation(splicedText, key: outboxKey)
        }
        if surface == .spoken {
            splicedText = ConverseRequest.spliceSpokenSummaryInstruction(splicedText)
        }

        let newUserMessage: ConverseRequest.Message
        if newUserImageDataURIs.isEmpty {
            newUserMessage = ConverseRequest.Message(role: "user", content: .text(splicedText))
        } else {
            let parts: [ConverseRequest.Part] =
                [.text(splicedText)] + newUserImageDataURIs.map { ConverseRequest.Part.imageURL($0) }
            newUserMessage = ConverseRequest.Message(role: "user", content: .parts(parts))
        }

        return trimmed + [newUserMessage]
    }

    // MARK: - Private — request construction

    /// Build the stateless `POST /v1/chat/completions` request carrying the
    /// full client-owned history. Only known gateways get extra usage
    /// options. No session header or `conversation` field.
    private static func buildRequest(
        ref: RemoteAgentRef,
        url: URL,
        token: String,
        authScheme: RemoteAgentAuthScheme = .bearer,
        model: String? = nil,
        priorTurns: [ConverseRequest.Message],
        newUserText: String,
        newUserImageDataURIs: [String] = [],
        newUserTextFileBlocks: [(filename: String, text: String)] = [],
        newUserServerFileRefs: [(originalName: String, storedKey: String)] = [],
        newUserImageFileRefs: [(storedKey: String, filename: String)] = [],
        newUserTextFileServerRefs: [(originalName: String, storedKey: String)] = [],
        // Count of this turn's unreachable server files — see `assembleMessages`.
        newUserUnavailableFileCount: Int = 0,
        fileServerReady: Bool = false,
        // The folder this dispatch names for its reply's files — see `send`.
        outboxKey: String? = nil,
        streaming: Bool
    ) -> URLRequest {
        // `URL.appending(path:)` (iOS 16+) preserves the user's optional
        // trailing slash and avoids URLComponents round-trip surprises.
        // Conduck deploys iOS 26.5+ so no `#available` guard.
        let endpoint = url.appending(path: "v1/chat/completions")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = Constants.remoteAgentConverseRequestTimeout

        // `.bearer` sets the Authorization header; `.none` (keyless) omits it.
        // The caller's configured-gate guarantees a non-empty token for `.bearer`.
        authScheme.apply(to: &request, token: token)
        request.setValue(streaming ? "text/event-stream, application/json" : "application/json",
                         forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body = ConverseRequest(
            messages: assembleMessages(
                priorTurns: priorTurns,
                newUserText: newUserText,
                newUserImageDataURIs: newUserImageDataURIs,
                newUserTextFileBlocks: newUserTextFileBlocks,
                newUserServerFileRefs: newUserServerFileRefs,
                newUserImageFileRefs: newUserImageFileRefs,
                newUserTextFileServerRefs: newUserTextFileServerRefs,
                newUserUnavailableFileCount: newUserUnavailableFileCount,
                fileServerReady: fileServerReady,
                outboxKey: outboxKey
            ),
            stream: streaming,
            model: model,
            gateway: ref
        )

        // `ConverseRequest` is pure value-data (`String` + `Bool` — no
        // floats / dates / Data / custom encoders); `JSONEncoder.encode`
        // cannot fail for this shape. If a future refactor introduces a
        // fallible field, the runtime trap surfaces the regression loudly
        // rather than silently mis-categorising it as
        // `.remoteAgentInvalidResponse` (a response-side taxonomy that
        // would mislead the user).
        request.httpBody = try! JSONEncoder().encode(body)

        return request
    }

    // MARK: - Foreground pinning session (the ONE recipe)

    /// Build the converse-budget ephemeral cert-pinning session + its trust
    /// evaluator for a FOREGROUND send. The ONE session recipe for every
    /// foreground converse dispatch (macOS composer, macOS retry, macOS share
    /// drain) — mirrors `FileServerClient.makeProbeSession` so a timeout / TLS /
    /// cache-posture change lands in all of them at once instead of silently
    /// diverging per call site. **The caller owns invalidation** (the client
    /// does not own its session — every call site supplies one).
    ///
    /// Load-bearing details:
    ///   - Pass `pinnedFingerprintHex: nil` for an unpinned ref: the evaluator
    ///     then falls through to default ATS, which is the recommended posture
    ///     for a publicly-trusted gateway. The session is still delegate-bearing,
    ///     so the redirect policy applies and a later re-pin needs no new wiring.
    ///   - `.ephemeral`, not `.shared`: a converse hop must not deposit the
    ///     gateway's responses in the system URL cache or carry system cookies.
    ///   - The CONVERSE timeouts (300 s request / 600 s resource), NOT the 15 s
    ///     Test-Connection budget: a self-hosted LLM routinely thinks for
    ///     minutes, and a shorter ceiling kills a live turn as a phantom
    ///     "Network Offline". `.ephemeral` defaults to 60 s, so both must be set
    ///     explicitly.
    static func makePinnedForegroundSession(
        pinnedFingerprintHex: String?
    ) -> (session: URLSession, evaluator: RemoteAgentTrustEvaluator) {
        let evaluator = RemoteAgentTrustEvaluator(pinnedFingerprintHex: pinnedFingerprintHex)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Constants.remoteAgentConverseRequestTimeout
        config.timeoutIntervalForResource = Constants.remoteAgentConverseResourceTimeout
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return (URLSession(configuration: config, delegate: evaluator, delegateQueue: nil), evaluator)
    }

    // MARK: - Private — transport

    /// Map a converse-hop transport `URLError` to the error the caller sees.
    /// Routed through `RemoteAgentTrustEvaluator.classifyTransportError` — the
    /// single source of truth every gateway probe already uses — so the converse
    /// hop and Test Connection can never drift on what counts as a cert failure.
    ///
    /// The signals come from the session's evaluator (no evaluator → `.empty`),
    /// which is what lets a PIN REJECTION be told apart from a
    /// benign cancel: the evaluator answers a mismatch with
    /// `cancelAuthenticationChallenge`, and URLSession surfaces that as
    /// `.cancelled` (-999) — byte-identical to the chat-thread Cancel button.
    /// Only a confirmed `pinRejected` upgrades `.cancelled` to a cert error; the
    /// default arm stays `CancellationError` so a user cancel never raises a
    /// spurious "Untrusted certificate" banner.
    ///
    /// `systemTrustRejected` comes from the same evaluator and is threaded
    /// through, not hardcoded: without it the lane a user actually converses on
    /// could never report a certificate problem at all. The cold-tunnel posture
    /// survives because both signals are POSITIVE — a transient
    /// `.secureConnectionFailed` (-1200) never reached a cert challenge, so both
    /// are false and it stays retryable.
    /// Every verdict comes from ONE `attemptSignals` snapshot off the evaluator
    /// that answered this attempt's challenge. There is deliberately no
    /// loose-Bool overload: any such surface silently drops
    /// `pinComparisonUnsupported`, and a key Conduck cannot fingerprint goes back
    /// to reporting as a possible interception.
    ///
    /// `isTaskCancelled` is REQUIRED and has no default, because a default is
    /// exactly how the bug it exists for got shipped. `URLError.cancelled`
    /// (-999) is not proof of a user cancel: a peer that resets the stream
    /// mid-request — a tunnel hiccup, a gateway dropping a large upload — is
    /// reported with the same code. Conduck is the only party that knows whether
    /// IT cancelled, and `Task.isCancelled` is that answer (`cancelInFlight()`
    /// cancels the enclosing task, and cancellation is sticky once set). Callers
    /// must read it INSIDE the catch, after the await failed — a value captured
    /// before the await is necessarily false and could never observe a Stop.
    static func mapTransportError(
        _ code: URLError.Code,
        signals: RemoteAgentTrustEvaluator.AttemptTrustSignals,
        isTaskCancelled: Bool
    ) -> Error {
        switch RemoteAgentTrustEvaluator.classifyTransportError(code, signals: signals) {
        case .blockedByATS:
            // -1022: refused from the URL string before any connect, so nothing
            // was sent and no gateway was involved. Reported as its own code
            // rather than as unreachable — "check your server is running" would
            // send the user to a machine that was never contacted.
            return AppError.insecureConnectionBlocked
        case .timeout:
            return AppError.remoteAgentTimeout
        case .unreachable:
            return AppError.remoteAgentUnreachable
        case .notEstablished:
            return AppError.remoteAgentNotEstablished
        case .offline:
            // Reuses the existing generic offline case rather than minting a
            // gateway-flavoured twin: its copy ("No internet. Conduck needs
            // Wi-Fi or cellular to work.") is already exactly right, and it
            // correctly stops implicating the user's server.
            //
            // Verified safe for this lane: `shouldPreserveForRetry` is false for
            // code 3 (only `persistentNetworkFailure` and two STT cases are
            // true), so nothing gets queued into `PendingRetryStore`; and no
            // gateway send path reads `maxAttempts`, so its value of 3 cannot
            // resurrect automatic retries here.
            //
            // THE THIRD MECHANISM, and the one this audit originally missed:
            // the SYSTEM's own transfer service. On iOS the converse hop runs
            // on a background `URLSession`, which holds an undispatched request
            // until connectivity returns and re-attempts a failed CONNECTION
            // out of process — neither behaviour configurable, and neither
            // visible to this file. It does not breach the invariant, and the
            // distinction is worth stating precisely: that is ONE dispatch
            // whose bytes have not left yet, not a second send of a turn the
            // app already delivered. Never-silent-retry governs re-sending, and
            // nothing in the app re-enqueues a converse turn under any
            // condition. What the app owes the user there is honesty about the
            // wait, not a bound on it — see `BackgroundRemoteAgent`'s header
            // and `LiveTurnPhaseResolver`.
            //
            // The invariant holds on every lane — retry stays a user tap.
            return AppError.noInternetConnection
        case .untrustedCert:
            // This device rejected the chain. NOT a mismatch: no pin disagreed,
            // nothing changed, and there is no pin to remove — removing one
            // would only fall back on the system trust that just refused. The
            // fix is on the server, and this case's copy names it.
            return AppError.remoteAgentCertUntrusted
        case .certMismatch:
            // A pin disagreed with a chain the system DID trust — the ONLY class
            // that may say the connection may be intercepted. The remedy is to
            // STOP and check, never to edit the pin: dropping it here switches off
            // the control that just caught something, and "the certificate
            // changed" is a guess this app has no evidence for. The one place
            // clearing a saved fingerprint is legitimate is
            // `.certKeyUnpinnable`, where nothing was caught because nothing was
            // compared.
            return AppError.remoteAgentCertMismatch
        case .certKeyUnpinnable:
            // System trust PASSED and the pin was never compared — the leaf's
            // key algorithm has no SPKI prefix Conduck can hash. Separate code
            // from `.certMismatch` so this user is never told their connection
            // may be intercepted over a certificate that is fine.
            return AppError.remoteAgentCertKeyUnpinnable
        case .cancelled:
            // A user-initiated task cancel (the chat-thread Cancel,
            // background-session teardown, structured-concurrency
            // cancellation) MUST NOT masquerade as a cert error. Re-throw as a
            // `CancellationError` so callers can treat it as a benign abort
            // distinct from any `.remoteAgent*` failure.
            //
            // But ONLY when this task was actually cancelled. A -999 with no
            // cancellation behind it came from the far side, and calling that a
            // cancel is the worst possible answer: the failure writers treat a
            // cancel as "not a gateway verdict" and persist NO classification,
            // so the turn renders the bare generic "wasn't delivered" copy with
            // no cause, no Troubleshoot, and — because Diagnostics filters on a
            // non-nil failure code — no record that it ever happened.
            // `.remoteAgentUnreachable` is the honest verdict: something
            // interrupted the connection, and delivery is UNCERTAIN (the request
            // may well have reached the gateway), which is precisely what that
            // case's copy says.
            guard isTaskCancelled else { return AppError.remoteAgentUnreachable }
            return CancellationError()
        }
    }

    /// Execute the request, mapping URLError → AppError. The bearer header
    /// is on the request object; we never echo request material into the
    /// thrown error.
    private static func performRequest(
        _ request: URLRequest,
        transport: Transport,
        onReplyDelta: ReplyDelta?
    ) async throws -> (Data, URLResponse) {
        do {
            #if !os(watchOS)
            if let onReplyDelta {
                return try await readReply(request, session: transport.session, onReplyDelta: onReplyDelta)
            }
            #endif
            return try await transport.session.data(for: request)
        } catch let error as URLError {
            // `.empty` for a lane with no evaluator: no challenge was answered,
            // so there is no verdict to read — never a posture inferred from
            // whether a pin happens to be configured.
            //
            // `Task.isCancelled` is read HERE, after the await failed, so a Stop
            // tapped during the request is observed. (A peer reset and a Stop can
            // still race; the catch reports whichever is true when it runs.
            // Attributing that exactly would need a per-turn cancellation token,
            // which buys nothing the user can perceive.)
            throw mapTransportError(
                error.code,
                signals: transport.evaluator?.attemptSignals ?? .empty,
                isTaskCancelled: Task.isCancelled
            )
        } catch is CancellationError {
            // Preserve an upstream cancellation as-is rather than collapsing
            // it to `.remoteAgentUnreachable` — a cancelled turn is benign.
            throw CancellationError()
        } catch let error as AppError {
            throw error
        } catch {
            // Non-URLError transport failure — collapse to unreachable.
            throw AppError.remoteAgentUnreachable
        }
    }

    #if !os(watchOS)
    /// Keep the caller's trust delegate and issue one POST. A compatible
    /// server may answer with a single JSON body even when asked to stream.
    /// Return that body (including HTTP errors) to the same strict decoder.
    private static func readReply(
        _ request: URLRequest, session: URLSession, onReplyDelta: @escaping ReplyDelta
    ) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        let task = bytes.task
        return try await withTaskCancellationHandler {
            var stream = ConverseEventStream()
            do {
                let events = ConverseEventStream.accepts(response)
                var pending = Data()
                var previewBytes = 0
                for try await byte in bytes {
                    if pending.count == Constants.maxBackgroundResponseBytes {
                        throw AppError.remoteAgentInvalidResponse
                    }
                    pending.append(byte)
                    // Bound unfinished lines even if a peer never sends a break.
                    if events && (byte == 10 || byte == 13 || pending.count >= 4096) {
                        if let delta = try stream.append(pending), previewBytes < ConverseTurnHandle.draftByteLimit {
                            previewBytes += delta.utf8.count
                            try Task.checkCancellation()
                            await onReplyDelta(delta)
                        }
                        if stream.receivedDone {
                            let answer = try stream.finish()
                            task.cancel()
                            try Task.checkCancellation()
                            return (answer, response)
                        }
                        pending.removeAll(keepingCapacity: true)
                    }
                }
                try Task.checkCancellation()
                if !events { return (pending, response) }
                if !pending.isEmpty { _ = try stream.append(pending) }
                return (try stream.finish(), response)
            } catch {
                task.cancel()
                try Task.checkCancellation()
                if stream.interrupted(by: error) { throw AppError.remoteAgentStreamInterrupted }
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }
    #endif

    // MARK: - Private — response decode

    /// Map HTTP status via the backend's status map; on 2xx decode the body
    /// and return `choices[0].message.content`. Never logs the body or
    /// auth material.
    private static func decodeReply(
        data: Data,
        response: URLResponse,
        backend: RemoteAgentBackend,
        streaming: Bool
    ) throws -> String {
        guard let http = response as? HTTPURLResponse else {
            throw AppError.remoteAgentInvalidResponse
        }

        // Body-aware mapping FIRST: a structured adapter wire code, or a
        // 400/404/413 whose body names the problem (no-vision model, image too
        // large, context overflow, bad model id). The `(Int)->` status map
        // never sees the body, so this dedicated pass runs before it — only
        // the specific bodies match (others fall through to the existing
        // status map unchanged). Thrown as `ClassifiedRemoteAgentFailure` so
        // the failure writers can persist the classification — catch
        // it BEFORE `catch let error as AppError`.
        if let classified = Self.classifyBodyError(status: http.statusCode, body: data, streaming: streaming) {
            throw classified
        }

        if let mapped = backend.statusMap.map(http.statusCode) {
            throw mapped
        }

        // 2xx — decode tolerant body, extract reply content.
        let decoded: ConverseResponse
        do {
            decoded = try JSONDecoder().decode(ConverseResponse.self, from: data)
        } catch {
            throw AppError.remoteAgentInvalidResponse
        }

        guard let reply = decoded.firstReplyContent else {
            throw AppError.remoteAgentInvalidResponse
        }
        return reply
    }

    // MARK: - Body-aware error mapping (shared by both send paths)

    /// Map a gateway rejection that only the response BODY can disambiguate to a
    /// concrete, non-retryable `AppError` (the `(Int)->AppError?` status map sees
    /// only the code). Called from BOTH `RemoteAgentClient.decodeReply` and the
    /// `BackgroundRemoteAgent` delegate, BEFORE the status map, so these surface
    /// a clear, actionable error instead of the generic retryable `.apiFailure`
    /// ("Something glitched on our end").
    ///
    /// Pure-status rejections (408/429) live in `RemoteAgentStatusMap` instead —
    /// they need no body and so apply to all four send paths automatically; this
    /// pass is only for the cases where the status alone is ambiguous (a 400 or
    /// 404 can mean several different things).
    ///
    /// Rules (only on 400 / 404 / 413), first match wins:
    /// 1. vision-unsupported — `/unsupported.*content/i`, `/image.*not.*support/i`,
    ///    `/support.*image/i`, or `/image.*input/i` → `.remoteAgentVisionUnsupported`.
    /// 2. image-too-large — status 413, or `/image.*too.*large/i` → `.remoteAgentImageTooLarge`.
    /// 3. context-too-long — `/maximum context length/i` or `/context_length_exceeded/i`
    ///    → `.remoteAgentContextTooLong` (history/attachments overflow the window).
    /// 4. model-unavailable — `/not a valid model/i`, `/no endpoints found for/i`,
    ///    or `/embedding model/i` → `.remoteAgentModelUnavailable` (typo'd / delisted /
    ///    non-chat model id; the user hand-types this).
    /// 5. otherwise `nil` (fall through to the existing status map).
    ///
    /// **Vision is checked first on purpose.** OpenRouter rejects an image to a
    /// text-only model with `404 "No endpoints found that support image input"`
    /// (matches `support.*image`), while a bad model id gives `404 "No endpoints
    /// found for <model>"` (matches `no endpoints found for`). Keeping vision
    /// ahead of model-unavailable keeps those two 404 shapes distinct.
    ///
    /// Matching prefers the structured top-level `error.message` (so OpenRouter's
    /// `metadata.raw` provider-wrapper text can't false-match), falling back to
    /// the whole-body string for gateways that don't use that envelope.
    ///
    /// Never logs the body (privacy — replies/errors are not logged).
    static func mapBodyError(status: Int, body: Data) -> AppError? {
        classifyBodyError(status: status, body: body)?.appError
    }

    /// Full-fidelity variant of `mapBodyError`: the mapped `AppError` PLUS the
    /// structured adapter-contract wire code when the body carried one.
    ///
    /// **Wire code first (revision 1.3).** A structured `error.code` matching
    /// the frozen `AdapterWireCode` vocabulary classifies EXACTLY, at any
    /// 4xx/5xx — the contract says clients key on the code, prose is free. An
    /// unknown / absent code falls through to the regex heuristics below,
    /// which keep their original narrow status gate (400/404/413 + the 422
    /// model-required carve-out) — a code upgrade must never widen what the
    /// heuristics can claim.
    static func classifyBodyError(status: Int, body: Data, streaming: Bool = false) -> ClassifiedRemoteAgentFailure? {
        if (400..<600).contains(status),
           let raw = Self.extractErrorCode(from: body),
           let code = AdapterWireCode(rawValue: raw) {
            return ClassifiedRemoteAgentFailure(appError: code.appError, wireCode: code)
        }
        if let heuristic = Self.heuristicBodyError(status: status, body: body) {
            return ClassifiedRemoteAgentFailure(appError: heuristic, wireCode: nil)
        }
        return StreamingRefusal.classify(status: status, body: body, streaming: streaming)
    }

    private static func heuristicBodyError(status: Int, body: Data) -> AppError? {
        // 422 is admitted ONLY for the model-required check below, never for the
        // rest of this pass. OpenAI-compatible servers built on FastAPI (vLLM,
        // several LiteLLM deployments) answer a MISSING `model` with an
        // Unprocessable-Entity validation envelope rather than a 400, so without
        // 422 those rejections skip the pass entirely and surface as the generic
        // retryable `.apiFailure`. But the eligibility of 400/404/413 for the
        // vision / image-size / context shapes is PINNED by test — a 422 must not
        // become vision-eligible just because its body happens to match. Hence the
        // narrow admission here and the wider guard for everything else.
        guard status == 400 || status == 404 || status == 413 || status == 422 else { return nil }

        // Prefer the structured `{"error":{"message":"…"}}` field; fall back to
        // the raw body for non-OpenAI-envelope gateways.
        let text = Self.extractErrorMessage(from: body)
            ?? String(data: body, encoding: .utf8)
            ?? ""

        func matchesModelRequired() -> Bool {
            text.range(of: "model is required", options: [.regularExpression, .caseInsensitive]) != nil
                || text.range(of: "model.*required.*propert", options: [.regularExpression, .caseInsensitive]) != nil
                || text.range(of: "must provide a model", options: [.regularExpression, .caseInsensitive]) != nil
                || text.range(of: "model parameter is required", options: [.regularExpression, .caseInsensitive]) != nil
                || text.range(of: "missing.*required.*model", options: [.regularExpression, .caseInsensitive]) != nil
        }

        // A model was not merely WRONG — none was sent at all, and this gateway
        // insists on one. Distinct from `.remoteAgentModelUnavailable` ("check the
        // model name") because there is no name to check: the fix is to SET one.
        // Ollama, vLLM, and a LiteLLM without a configured default all land here,
        // and it is the commonest failure of a hand-configured custom gateway —
        // whose model field is `.optional`, so nothing blocks an empty save.
        // Checked FIRST so it owns the 422 slot outright.
        if matchesModelRequired() {
            return .remoteAgentModelRequired
        }

        // Everything below is pinned to 400/404/413 (see the guard note above).
        guard status != 422 else { return nil }

        func matches(_ pattern: String) -> Bool {
            text.range(
                of: pattern,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
        }

        if matches("unsupported.*content")
            || matches("image.*not.*support")
            || matches("support.*image")
            || matches("image.*input") {
            return .remoteAgentVisionUnsupported
        }

        // Image-too-large is a 400/413 concept; a 404 here never reaches this
        // branch (its only image-specific shape is the vision-unsupported one
        // matched above — a bare model-not-found 404 returns nil below).
        if status == 413 || matches("image.*too.*large") {
            return .remoteAgentImageTooLarge
        }

        if matches("maximum context length") || matches("context_length_exceeded") {
            return .remoteAgentContextTooLong
        }

        if matches("not a valid model")
            || matches("no endpoints found for")
            || matches("embedding model") {
            return .remoteAgentModelUnavailable
        }

        return nil
    }

    /// Pull the OpenAI/OpenRouter-style `error.message` string out of an error
    /// body, ignoring nested `metadata.raw` provider-wrapper text. Returns `nil`
    /// when the body isn't that envelope (caller falls back to the raw string).
    private static func extractErrorMessage(from body: Data) -> String? {
        struct Envelope: Decodable { struct Err: Decodable { let message: String? }; let error: Err? }
        return (try? JSONDecoder().decode(Envelope.self, from: body))?.error?.message
    }

    /// Pull the adapter-contract `error.code` out of an error body. Tolerates
    /// a numeric code (some OpenAI-compatible stacks send `"code": 400`) by
    /// stringifying it — a number never matches the frozen vocabulary, so it
    /// classifies as no-code rather than mis-decoding the whole envelope.
    private static func extractErrorCode(from body: Data) -> String? {
        struct Envelope: Decodable {
            struct Err: Decodable {
                let code: String?
                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    if let s = try? container.decode(String.self, forKey: .code) {
                        code = s
                    } else if let i = try? container.decode(Int.self, forKey: .code) {
                        code = String(i)
                    } else {
                        code = nil
                    }
                }
                private enum CodingKeys: String, CodingKey { case code }
            }
            let error: Err?
        }
        return (try? JSONDecoder().decode(Envelope.self, from: body))?.error?.code
    }
}
