// SPDX-License-Identifier: Apache-2.0

// ConduckTests
// PendingRetrySurfaceHandoffTests.swift
//
// What a RETRY SURFACE does with the queue, in the two ways it can be checked.
//
// The defects this pins are all about a surface treating a queue as a slot. The
// iOS card read the whole queue, took the first entry, reserved nothing and
// showed no count, so a second parked recording was invisible and two surfaces
// could transcribe the same one; the macOS window returned to `.idle` after
// finishing the newest, and `.error` is the only state its popover draws a
// Retry control in, so everything behind that capture became unreachable until
// an unrelated capture failed; and an exempt Work capture — one the desk never
// accepted, which nothing expires — had no way out but discarding every parked
// recording from Settings.
//
// TWO KINDS OF CHECK, because neither reaches the other's half:
//
//   • BEHAVIOURAL, against an isolated `PendingRetryStore`. The sequence a
//     surface performs — reserve one, finish exactly it, ask what is left — is
//     driven end to end over a real directory and a real cross-process lock.
//     What it cannot see is whether the surfaces actually perform it: they are
//     a SwiftUI root and a macOS-only `@Observable` service driving a live
//     `STTClient`, neither constructible here.
//   • SOURCE, over comment-stripped release code. That is where "which store
//     operation does this surface call" and "does the macOS window settle into
//     a state that offers the next tap" are decided, and both are matters of
//     WHERE a statement sits, which no runtime case in this bundle can reach.
//     Same technique and same helpers as `HeadlessRefusalLaneDriftGuardTests`.
//
// The legacy-caller census is the load-bearing source check. Every lease-BLIND
// operation it names — `clear(ifCurrentID:)`, `recordPublicationState(id:)` and
// `updateAttemptIfCurrent(id:)` — reached zero callers and no longer exists on
// the store; `load()` survives only as the control the durability cases measure
// `claimNext` against, and no production file may reach it either. The rows stay
// as guards against the shapes returning: each acts on a capture whether or not
// the caller still holds it, so one caller is one place two surfaces can finish
// the same recording. The census is an EXACT set on both sides: a new legacy
// caller fails it, and so does a listed one that has been migrated, which is
// what stops the allowlist outliving its reasons — every set is now empty, and
// an empty expectation is what a returning caller fails against.

import XCTest
@testable import Conduck

final class PendingRetrySurfaceHandoffTests: XCTestCase {

    private var container: URL!
    private var defaults: InMemoryDefaultsStore!
    private var store: PendingRetryStore!

    override func setUp() {
        super.setUp()
        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("retry-surface-\(UUID().uuidString)", isDirectory: true)
        defaults = InMemoryDefaultsStore()
        store = PendingRetryStore(containerURL: container, defaults: defaults)
    }

    override func tearDown() {
        if let container { try? FileManager.default.removeItem(at: container) }
        store = nil
        defaults = nil
        container = nil
        super.tearDown()
    }

    // MARK: - The sequence a surface performs

    /// r5a#4, behaviourally. Two captures are waiting; the surface finishes the
    /// one it was offered. What must be true afterwards is everything the card
    /// and the macOS window read to decide whether they still offer a retry: the
    /// count is one lower and NOT zero, and the next tap is offered the OTHER
    /// capture with its own bytes.
    ///
    /// On the old code the count did not exist — `hasPending()` answered a
    /// boolean, the card showed no number, and `DictationService` set `.idle`
    /// after a terminal finish, which is the state its popover draws no audio
    /// Retry in. Nothing here could be spelled against it.
    func testFinishingOneOfTwoLeavesTheSurfaceRetryCapableWithTheCountDecremented() async throws {
        let older = Self.metadata(at: Date().addingTimeInterval(-120), destination: .work)
        let newer = Self.metadata(at: Date(), destination: .work)
        try await store.save(audioData: Data("older".utf8), metadata: older, workImageData: nil)
        try await store.save(audioData: Data("newer".utf8), metadata: newer, workImageData: nil)

        let claimed = await store.claimNext()
        let offered = try XCTUnwrap(claimed, "two captures are waiting")
        XCTAssertEqual(offered.id, newer.id, "the queue is offered newest first")

        let cleared = await store.clear(offered)
        XCTAssertTrue(cleared, "the holder finishes its own capture")

        let remaining = await store.pendingCount()
        XCTAssertEqual(
            remaining, 1,
            """
            A terminal finish must leave the surface retry-capable when anything \
            is still waiting. This is the number the card renders and the number \
            `DictationService` settles its state on; reading it as zero is how \
            the second recording became unreachable.
            """
        )

        let offeredNext = await store.claimNext()
        let next = try XCTUnwrap(
            offeredNext,
            "the capture behind the finished one is offered to the next tap"
        )
        XCTAssertEqual(next.id, older.id)
        XCTAssertEqual(next.entry.audioData, Data("older".utf8), "with its OWN recording")
    }

    /// The other half of the same rule: a surface that gives its reservation
    /// back leaves the capture immediately takeable, rather than parked for the
    /// ten minutes the lease would otherwise run. Every outcome in
    /// `ContentView.attemptPendingRetry` and `DictationService.attemptRetry`
    /// that leaves the capture waiting reaches `release`.
    func testAReleasedCaptureIsOfferedAgainAtOnceAndIsStillCounted() async throws {
        let waiting = Self.metadata(destination: .chat)
        try await store.save(audioData: Data("waiting".utf8), metadata: waiting, workImageData: nil)

        let firstClaim = await store.claimNext()
        let first = try XCTUnwrap(firstClaim)
        await store.release(first)

        let stillWaiting = await store.pendingCount()
        XCTAssertEqual(stillWaiting, 1, "releasing finishes nothing")
        let secondClaim = await store.claimNext()
        let second = try XCTUnwrap(
            secondClaim,
            "a released capture is takeable at once, not after the lease lapses"
        )
        XCTAssertEqual(second.id, waiting.id)
        XCTAssertNotEqual(second.token, first.token, "and the next holder gets its own token")
    }

    /// The control that says why the release matters, and the exact state the
    /// surfaces' "Another window is finishing this recording" sentence
    /// describes: a reservation nobody handed back leaves a capture that is
    /// still WAITING — so the card stays up — and unclaimable, so the next tap
    /// finds nothing. A surface that dropped the release on one of its refusal
    /// paths would strand its own recording exactly this way.
    func testAnUnreleasedReservationLeavesACaptureCountedButUnclaimable() async throws {
        let waiting = Self.metadata(destination: .chat)
        try await store.save(audioData: Data("waiting".utf8), metadata: waiting, workImageData: nil)

        let held = await store.claimNext()
        _ = try XCTUnwrap(held)

        let counted = await store.pendingCount()
        XCTAssertEqual(counted, 1, "it is still waiting")
        let offeredAgain = await store.claimNext()
        XCTAssertNil(
            offeredAgain,
            "and no second surface may take it, which is what the busy sentence says"
        )
    }

    // MARK: - Discard (O-16)

    /// The discard affordance, behaviourally: it takes the capture the card is
    /// offering and removes EXACTLY that one — its record, its recording and its
    /// screenshot — leaving every other waiting capture byte-identical.
    ///
    /// `clear()` (discard everything) is the operation this must not be: it
    /// would also delete a capture another surface is in the middle of
    /// finishing, and the person asked to be rid of one recording.
    func testDiscardingTheOfferedCaptureRemovesExactlyThatOne() async throws {
        let keep = Self.metadata(at: Date().addingTimeInterval(-120), destination: .work)
        let discard = Self.metadata(at: Date(), destination: .work)
        try await store.save(audioData: Data("keep".utf8), metadata: keep, workImageData: nil)
        try await store.save(
            audioData: Data("discard".utf8),
            metadata: discard,
            workImageData: Data("picture".utf8)
        )

        let claimed = await store.claimNext()
        let offered = try XCTUnwrap(claimed)
        XCTAssertEqual(offered.id, discard.id)
        let discarded = await store.clear(offered)
        XCTAssertTrue(discarded)

        let remaining = await store.pendingCount()
        XCTAssertEqual(remaining, 1, "exactly one capture left")
        let survivorClaim = await store.claimNext()
        let survivor = try XCTUnwrap(survivorClaim)
        XCTAssertEqual(survivor.id, keep.id)
        XCTAssertEqual(survivor.entry.audioData, Data("keep".utf8))

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: container.appendingPathComponent(
                    PendingRetryFiles.audio(discard.id, .work)
                ).path
            ),
            "the discarded recording is gone from the device"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: container.appendingPathComponent(
                    PendingRetryFiles.workImage(discard.id)
                ).path
            ),
            "and so is its screenshot"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: container.appendingPathComponent(
                    PendingRetryFiles.audio(keep.id, .work)
                ).path
            ),
            "the recording nobody discarded is untouched"
        )
    }

    // MARK: - The legacy-caller census (r5a#5)

    /// No production code may still reach this store through an operation that
    /// cannot tell whether its caller holds the capture.
    ///
    /// EXACT SETS, both directions. A file that starts calling one of these
    /// fails; so does a file listed here that has stopped, because an allowlist
    /// that outlives its reasons is how the next reviewer concludes the
    /// migration is incomplete when it is done.
    ///
    /// KNOWN LIMIT, stated rather than implied: the needles are literal call
    /// text, so a caller that first binds the store to a local (`let queue =
    /// PendingRetryStore.shared; await queue.load()`) is invisible to them. The
    /// two ways production code actually reaches this store are the singleton
    /// and `InAppAudioRecorder`'s injected `retryLane`, and both are covered.
    func testNoProductionCallerRemainsOnTheSupersededQueueOperations() throws {
        let expected: [String: Set<String>] = [
            // Read EVERY parked recording into memory and reserve none of them.
            // Zero callers: both retry surfaces select through `claimNext`.
            "PendingRetryStore.shared.load()": [],
            "retryLane.load()": [],

            // Finish a capture without holding it. Zero callers: the three
            // arming lanes — `PendingRetryGuard`, `InAppAudioRecorder` and the
            // Shortcuts intent — reserve the capture they minted with
            // `claim(id:duration:)` and finish it through `clear(_ claim:)`.
            // The operation itself is gone; the row keeps the shape from coming
            // back under its old name.
            "clear(ifCurrentID:": [],

            // Count an attempt against a capture without holding it. The
            // operation itself is gone; this row keeps the shape from coming
            // back under its old name.
            "updateAttemptIfCurrent(": [],

            // Write a verdict about a capture without holding it. Gone for the
            // same reason: the intent process holds a reservation over the
            // capture it minted, so its verdict is token-checked.
            "recordPublicationState(id:": [],
        ]

        var actual: [String: Set<String>] = expected.mapValues { _ in [] }
        // The store itself is scanned like every other production file: it no
        // longer DECLARES any of these, so there is nothing here to exempt, and
        // a call to one from inside the store would be as lease-blind as a call
        // from anywhere else.
        for path in try Self.productionSwiftPaths() {
            let source = Self.callText(
                RefusalLaneSource.stripComments(
                    try String(contentsOf: RefusalLaneSource.projectContainerURL
                        .appendingPathComponent(path), encoding: .utf8)
                )
            )
            for needle in expected.keys where source.contains(needle) {
                actual[needle, default: []].insert(path)
            }
        }

        for (needle, files) in expected {
            XCTAssertEqual(
                actual[needle] ?? [], files,
                """
                `\(needle)` is superseded by the claim API and is lease-BLIND — it \
                acts on a capture whether or not the caller still holds it. \
                Expected exactly \(files.sorted()), found \((actual[needle] ?? []).sorted()). \
                A new entry is a place two surfaces can finish the same recording; \
                a missing one means this allowlist and its reasons are stale.
                """
            )
        }
    }

    /// Rule 0 for the census: the scan actually reads production sources and the
    /// needles actually match call text. Without it a broken path derivation or
    /// a comment stripper that ate the file would report a clean migration.
    func testTheCensusScanReachesProductionSourceAndItsNeedlesMatch() throws {
        let paths = try Self.productionSwiftPaths()
        XCTAssertGreaterThan(paths.count, 300,
                             "The production scan found \(paths.count) files; the path derivation is broken.")
        XCTAssertTrue(paths.contains(Self.storePath))
        XCTAssertFalse(paths.contains { $0.contains("Tests") },
                       "Test sources must stay out: they may drive the superseded API deliberately.")

        // The needles are matched against whitespace-collapsed, comment-stripped
        // text, so a call broken across lines still reads as one.
        let sample = Self.callText(RefusalLaneSource.stripComments("""
        _ = await PendingRetryStore.shared.recordPublicationState(
            id: captureID,
            transcript: nil,
            publicationState: .published
        )
        """))
        XCTAssertTrue(sample.contains("recordPublicationState(id:"))
        // …and the CLAIM form is not mistaken for it.
        let claimForm = Self.callText(RefusalLaneSource.stripComments("""
        _ = await queue.recordPublicationState(
            claim, transcript: nil, publicationState: .published
        )
        """))
        XCTAssertFalse(claimForm.contains("recordPublicationState(id:"))
    }

    // MARK: - The surfaces' shape

    /// The iOS card selects through the claim API, hands the reservation back on
    /// every outcome that leaves the capture waiting, and re-reads the count
    /// after the one outcome that finishes it.
    ///
    /// `runPendingRetry` holds the whole rule in three statements, and the check
    /// is that those three are what it holds: without the single `release` after
    /// `attemptPendingRetry`, each refusal path would have to remember it, which
    /// is exactly the duty the old code got wrong.
    func testTheCardSelectsReservesAndCountsThroughTheClaimAPI() throws {
        let path = "Conduck/ContentView.swift"
        let source = try RefusalLaneSource.source(at: path)

        let run = try RefusalLaneSource.body(ofFunction: "runPendingRetry", in: source, path: path)
        XCTAssertTrue(run.contains("PendingRetryStore.shared.claimNext()"),
                      "The card no longer RESERVES the capture it retries, so the menu bar or a "
                      + "Shortcut host can transcribe and finish the same recording beside it.")
        XCTAssertTrue(run.contains("attemptPendingRetry(claim, target: target) == false"),
                      "The one place the reservation is handed back is gone; each refusal path "
                      + "now has to remember it, and one of them will not.")
        XCTAssertTrue(run.contains("PendingRetryStore.shared.release(claim)"),
                      "Nothing releases the reservation, so a refused retry parks its own "
                      + "recording for the whole lease.")

        let finish = try RefusalLaneSource.body(ofFunction: "finishPendingRetry", in: source, path: path)
        XCTAssertTrue(finish.contains("PendingRetryStore.shared.clear(claim)"),
                      "A finish that does not go through the claim can retire a capture this "
                      + "surface no longer holds.")
        XCTAssertTrue(finish.contains("PendingRetryGuard.cancelDeferredNotification(for: claim.id)"),
                      "The deferred `Recording Saved` notice survives the capture it announces.")
        XCTAssertTrue(finish.contains("PendingRetryStore.shared.waitingCount()"),
                      "The card no longer re-reads what is WAITING after finishing one. "
                      + "`pendingCount()` is the queue's depth and counts a capture its own lane "
                      + "still holds, so the card flashes a Try Again through every successful "
                      + "recording somebody makes; no re-read at all leaves a card standing for "
                      + "the NEXT capture reading as a retry that failed.")

        // The reservation is taken when the button is tapped, BEFORE the
        // confirmation is raised, so the dialog is bound to one exact capture;
        // the confirmed delete then acts on the reservation it was raised
        // about rather than re-selecting against a queue that may have moved.
        let offer = try RefusalLaneSource.body(
            ofFunction: "offerPendingRetryDiscard", in: source, path: path
        )
        XCTAssertTrue(offer.contains("PendingRetryStore.shared.claimNext()"),
                      "Discard must take the same reservation a retry does, or it deletes a "
                      + "capture another surface is finishing.")
        XCTAssertTrue(offer.contains("confirmingPendingRetryDiscard = true"),
                      "The confirmation is raised without a reservation, so the question is "
                      + "asked about no capture in particular.")

        let discard = try RefusalLaneSource.body(ofFunction: "discardPendingRetry", in: source, path: path)
        XCTAssertTrue(discard.contains("pendingRetryDiscard"),
                      "Discard must act on the reservation the confirmation was raised about, "
                      + "not on whatever the queue would hand it now.")
        XCTAssertTrue(discard.contains("finishPendingRetry(claim)"),
                      "Discard must retire exactly the claimed capture.")
        XCTAssertFalse(discard.contains("PendingRetryStore.shared.claimNext()"),
                       "Selecting at confirmation time re-answers `which capture` against a "
                       + "queue that may have changed while the dialog was on screen.")
        XCTAssertFalse(discard.contains("PendingRetryStore.shared.clear()"),
                       "`clear()` discards EVERY parked recording. The person asked to be rid of one.")

        // `true` is the surface's word for "the entry is retired", and exactly
        // one statement may say it — the one after the finish.
        let attempt = try RefusalLaneSource.body(ofFunction: "attemptPendingRetry", in: source, path: path)
        let claimsFinished = attempt.components(separatedBy: "return true").count - 1
        XCTAssertEqual(claimsFinished, 1,
                       "Only the path that actually retired the entry may report the capture "
                       + "finished; any other `return true` skips the release AND the clear.")
        let finished = try XCTUnwrap(attempt.range(of: "return true"))
        let finishCall = try XCTUnwrap(
            attempt.range(of: "await finishPendingRetry(claim)"),
            "The Chat lane no longer retires the entry before handing the words on."
        )
        XCTAssertLessThan(finishCall.upperBound, finished.lowerBound,
                          "The entry must be retired BEFORE the capture is reported finished.")
    }

    /// One capture's verdict may not withhold Retry from the queue behind it.
    ///
    /// The store answers with ONE code — the newest entry's — and the card that
    /// reads it speaks for every capture waiting. The relay parks exactly the
    /// entry that makes the difference visible: a published Work recording whose
    /// words a missing key refused, which is terminal (23), arriving on top of a
    /// Chat capture a reconnect would send. Deriving the button from that code
    /// took Retry off the whole card — and never gave it back, because the
    /// persisted code reads terminal again however the key was restored.
    ///
    /// BEHAVIOURAL for the premise (the store really does answer for the newest
    /// alone, and that answer really is terminal) and SOURCE for the rule, since
    /// the surface is a SwiftUI root nothing here can mount.
    func testTheCardsRetryIsNotWithheldByAVerdictAboutAnotherCapture() async throws {
        let older = Self.metadata(
            at: Date().addingTimeInterval(-120),
            destination: .chat,
            lastErrorCode: AppError.noInternetConnection.errorCode
        )
        let newer = Self.metadata(
            at: Date(),
            destination: .work,
            lastErrorCode: AppError.sttMissingAPIKey.errorCode,
            publicationState: .published
        )
        try await store.save(audioData: Data("older".utf8), metadata: older, workImageData: nil)
        try await store.save(audioData: Data("newer".utf8), metadata: newer, workImageData: nil)

        let waiting = await store.pendingCount()
        XCTAssertEqual(waiting, 2, "both captures are waiting")
        let armingCode = await store.pendingErrorCode()
        XCTAssertEqual(
            armingCode, AppError.sttMissingAPIKey.errorCode,
            "the store answers with the NEWEST entry's code and says nothing about the rest"
        )
        XCTAssertFalse(
            AppError.sttMissingAPIKey.isRetryable,
            "control: the newest entry's verdict is the terminal one this is about"
        )
        XCTAssertTrue(
            AppError.noInternetConnection.isRetryable,
            "control: the capture behind it is one a retry could still send"
        )

        let path = "Conduck/ContentView.swift"
        let source = try RefusalLaneSource.source(at: path)
        let refresh = try RefusalLaneSource.body(
            ofFunction: "refreshPendingRetryState", in: source, path: path
        )
        XCTAssertTrue(
            Self.callText(refresh).contains("pendingRetryIsRetryable = true"),
            """
            The refresh no longer RESTORES the retry affordance. Without it the card keeps \
            whatever verdict a previous attempt left, and a terminal one never comes back — the \
            person fixes the key and the button they need is still gone.
            """
        )
        XCTAssertFalse(
            Self.callText(refresh).contains("pendingRetryIsRetryable = pendingRetryErrorCode"),
            """
            The button is derived from the STORED code again. That code answers for the newest \
            capture alone, so a terminal one withholds Retry from every recording queued behind \
            it, and a re-read of the same code cannot tell a fixed configuration from the \
            failure it was written for.
            """
        )
        XCTAssertTrue(
            refresh.contains("pendingRetryErrorCode = await PendingRetryStore.shared.pendingErrorCode()"),
            "The stored code is still read — it is the card's Troubleshoot diagnosis, and only that."
        )
    }

    /// A queue change stepped aside for is REMEMBERED, and consumed when the
    /// state that stepped aside ends.
    ///
    /// The observer skips two states it can read for itself, and the store
    /// announces once: nothing re-posts the change. The exits re-read the queue
    /// for the capture they were working on, not for one CarPlay or the Watch
    /// relay parked meanwhile — so a recording arriving while a discard
    /// confirmation stood was invisible until the next lifecycle hop, which is
    /// the blindness the observer exists to close.
    func testAQueueChangeSteppedAsideForIsRememberedAndConsumed() throws {
        let path = "Conduck/ContentView.swift"
        let source = try RefusalLaneSource.source(at: path)

        let skip = try RefusalLaneSource.body(
            ofFunction: "handlePendingRetryQueueChange", in: source, path: path
        )
        XCTAssertTrue(
            Self.callText(skip).contains(Self.callText("""
            guard !isRetrying, !confirmingPendingRetryDiscard else {
                pendingRetryQueueChangeMissed = true
                return
            }
            """)),
            """
            The skip steps aside for other states than the two this surface owns, or it drops the \
            change on the floor. Both readings are the same defect: an announcement that comes \
            once and is not remembered is a capture nobody on this screen ever learns about.
            """
        )

        let run = try RefusalLaneSource.body(ofFunction: "runPendingRetry", in: source, path: path)
        XCTAssertTrue(
            run.contains("consumePendingRetryQueueChange(keepingVerdict: true)"),
            """
            A retry that stepped a change aside never consumes it, so the count on the card is \
            the one from before another surface parked a recording.
            """
        )

        let release = try RefusalLaneSource.body(
            ofFunction: "releasePendingRetryDiscard", in: source, path: path
        )
        XCTAssertTrue(
            release.contains("consumePendingRetryQueueChange(keepingVerdict: false)"),
            """
            Cancelling the confirmation ends the state that stepped the change aside and decides \
            nothing, so the full re-read belongs here — the card is otherwise stale until the \
            next foreground.
            """
        )

        let consume = try RefusalLaneSource.body(
            ofFunction: "consumePendingRetryQueueChange", in: source, path: path
        )
        XCTAssertTrue(
            consume.contains("guard pendingRetryQueueChangeMissed else { return }"),
            "The consumption fires whether or not anything was missed, so an ordinary exit "
            + "re-reads the queue for nothing."
        )
        XCTAssertTrue(
            consume.contains("pendingRetryQueueChangeMissed = false"),
            "A change consumed but not cleared is consumed again at the next exit."
        )
        XCTAssertTrue(
            consume.contains("PendingRetryStore.shared.waitingCount()"),
            "The consumption reads nothing from the queue, so the count it is for stays stale — "
            + "and it has to read what is WAITING, or a capture another surface is mid-way "
            + "through raises this card over a recording that is going fine."
        )
    }

    /// The macOS window's backlog state — r5a#4's other half.
    ///
    /// `.error` is the only state `DictationPopoverView` draws an audio Retry
    /// control in, so a terminal finish that returns to `.idle` with captures
    /// still waiting makes every one of them unreachable until an unrelated
    /// capture fails. The state is settled in ONE place, and the check is that
    /// the place still asks the queue what is left before choosing.
    func testTheMenuBarSettlesIntoAStateThatOffersTheNextTap() throws {
        let path = "Conduck/MenuBar/DictationService.swift"
        let source = try RefusalLaneSource.source(at: path)

        let settle = try RefusalLaneSource.body(
            ofFunction: "settleAfterFinishing", in: source, path: path
        )
        XCTAssertTrue(settle.contains("PendingRetryStore.shared.clear(claim)"),
                      "The finish no longer retires exactly the capture this window held.")
        XCTAssertTrue(settle.contains("PendingRetryGuard.cancelDeferredNotification(for: claim.id)"))
        XCTAssertTrue(settle.contains("await refreshPendingRetryCount()"),
                      "Nothing re-reads the queue after the finish, so the state below is chosen "
                      + "from a count taken before this capture left it.")

        let idle = try XCTUnwrap(
            settle.range(of: "state = .idle"),
            "The window never returns to idle, so a finished queue keeps offering a retry."
        )
        let backlog = try XCTUnwrap(
            settle.range(of: "state = .error("),
            "The window returns to idle with captures still waiting — the popover draws its "
            + "audio Retry only in `.error`, so everything behind the finished capture becomes "
            + "unreachable until an unrelated capture fails."
        )
        let gate = try XCTUnwrap(
            settle.range(of: "guard pendingRetryCount > 0 else"),
            "The idle/backlog choice is no longer gated on what is left in the queue."
        )
        XCTAssertLessThan(gate.upperBound, idle.lowerBound,
                          "Idle belongs INSIDE the guard's else — it is the answer for an empty queue.")
        XCTAssertLessThan(idle.upperBound, backlog.lowerBound,
                          "The backlog state must be the one reached when captures remain.")

        let retry = try RefusalLaneSource.body(ofFunction: "retryLast", in: source, path: path)
        XCTAssertTrue(retry.contains("PendingRetryStore.shared.claimNext()"),
                      "The menu bar no longer reserves the capture it retries.")
        // The attempt carries the run's cancellation identity, and `false` is
        // the answer a cancelled Retry gives — which is the same answer as "not
        // finished", so the release below covers it with no second exit.
        XCTAssertTrue(
            retry.contains("attemptRetry(claim, generation: generation) == false"),
            "The attempt no longer answers `false` for an unfinished capture, or no longer carries "
            + "the identity an Esc during its STT moves — and then a cancelled Retry retires the "
            + "entry and sends the words anyway."
        )
        XCTAssertTrue(retry.contains("PendingRetryStore.shared.release(claim)"),
                      "Nothing releases the reservation on a refusal, so this window parks its "
                      + "own recording for the whole lease.")
        // The COMPLETE block, not its three substrings. Each of the assertions
        // above survives a condition wrapped around the release — `if state ==
        // .recording`, say — and then a failed or cancelled Retry keeps its
        // reservation for the whole 600-second lease while the card, the desk
        // sheet and every Shortcut host are told the recording is busy.
        XCTAssertTrue(
            Self.callText(retry).contains(Self.callText("""
            if await attemptRetry(claim, generation: generation) == false {
                await PendingRetryStore.shared.release(claim)
            }
            """)),
            "The release is no longer the unconditional answer to an unfinished attempt: "
            + "\(retry.suffix(600))"
        )
    }

    /// The card says how many are waiting and offers a confirmed way out.
    ///
    /// The count is rendered only ABOVE one: at exactly one the headline already
    /// says a recording is waiting. The discard is confirmed because a Work
    /// capture the desk never accepted is exempt from expiry — those bytes are
    /// the only copy of what somebody said, and this is the one affordance that
    /// deletes them on purpose.
    func testTheCardShowsTheBacklogAndConfirmsTheDiscard() throws {
        let path = "Conduck/Views/Components/PendingRetryCard.swift"
        let source = try RefusalLaneSource.source(at: path)

        XCTAssertTrue(source.contains("pendingCount > 1"),
                      "The card renders the count unconditionally or not at all; at exactly one "
                      + "it repeats the headline, and at zero the card is not on screen.")
        XCTAssertTrue(source.contains("pendingRetry.card.count"))
        XCTAssertTrue(source.contains("pendingRetry.card.discard"))
        XCTAssertTrue(source.contains("confirmationDialog"),
                      "The discard is unconfirmed. It deletes the only copy of a recording.")
        XCTAssertTrue(source.contains("pendingRetry.card.discard.confirm.body"),
                      "The confirmation no longer says the recording cannot be recovered.")
        XCTAssertTrue(source.contains("role: .destructive"))
        XCTAssertTrue(source.contains("onDiscard()"),
                      "The confirmed action no longer reaches the host, so Discard does nothing.")
    }

    /// A successful fallback is additional information about the capture just
    /// retired. The queue's next capture still owns its count and diagnosis.
    func testWorkFallbackNoticePreservesTheSettledBacklogAndItsDiagnosis() throws {
        let path = "Conduck/MenuBar/DictationService.swift"
        let source = try RefusalLaneSource.source(at: path)
        let finish = try RefusalLaneSource.body(ofFunction: "finishWorkRetry", in: source, path: path)
        let settle = try XCTUnwrap(finish.range(of: "await settleAfterFinishing(claim, generation: generation)"))
        let notice = try XCTUnwrap(finish.range(of: "presentWorkRetryLocationNotice(generation: generation)"))
        XCTAssertLessThan(settle.upperBound, notice.lowerBound)
        XCTAssertTrue(Self.callText(finish).contains(Self.callText("""
            if outcome.savedInAllMaterials {
                presentWorkRetryLocationNotice(generation: generation)
            }
            """)))

        let presentation = try RefusalLaneSource.body(
            ofFunction: "presentWorkRetryLocationNotice", in: source, path: path
        )
        XCTAssertTrue(presentation.contains("guard stillCurrent(generation) else { return }"),
                      "A cancelled recovery must not paint over a newer capture.")
        XCTAssertTrue(Self.callText(presentation).contains(Self.callText(#"""
            if pendingRetryCount > 0, case .error(let backlogMessage, let isRetryable) = state {
                state = .error(message: backlogMessage + "\n" + notice, isRetryable: isRetryable)
                return
            }
            """#)), "The backlog message and retryability must survive before returning.")
        XCTAssertFalse(presentation.contains("lastError ="),
                       "The success notice must not erase the next capture's diagnosis code.")
        XCTAssertTrue(presentation.contains("presentRetryOutcome(notice, isRetryable: false, generation: generation)"),
                      "A finished queue gets a success receipt without offering another retry.")
    }

    /// Missing credentials, empty STT and send refusals use this same message
    /// field. Only the explicitly tagged successful recovery is informational.
    func testOnlySuccessfulWorkRecoveryCanShowAStandaloneInformationalRetryNotice() throws {
        let path = "Conduck/ContentView.swift"
        let source = try RefusalLaneSource.source(at: path)
        XCTAssertTrue(source.contains("else if retryShowsStandaloneNotice, let retryErrorMessage"))
        XCTAssertFalse(source.contains("else if let retryErrorMessage"),
                       "Ordinary errors without a queued capture must not render as success information.")
        XCTAssertTrue(source.contains("informational: Bool = false"))
        let present = try RefusalLaneSource.body(ofFunction: "presentRetryError", in: source, path: path)
        XCTAssertTrue(present.contains("retryShowsStandaloneNotice = informational"),
                      "Every new error must replace an earlier notice's informational classification.")
        let finish = try RefusalLaneSource.body(ofFunction: "finishWorkRetry", in: source, path: path)
        XCTAssertTrue(Self.callText(finish).contains(Self.callText("""
            if outcome.savedInAllMaterials {
                presentRetryError(WorkVoiceCaptureCoordinator.savedInAllMaterialsMessage, informational: true)
            }
            """)))
        XCTAssertEqual(source.components(separatedBy: "informational: true").count - 1, 1,
                       "Only the successful fallback is allowed to opt into the standalone notice.")
    }

    // MARK: - Fixtures

    /// `.../Conduck` relative paths of every SHIPPING Swift source, tests
    /// excluded.
    private static func productionSwiftPaths() throws -> Set<String> {
        let root = RefusalLaneSource.projectContainerURL
        guard let walker = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var paths: Set<String> = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let path = url.path.replacingOccurrences(of: root.path + "/", with: "")
            guard !path.contains("Tests") else { continue }
            paths.insert(path)
        }
        return paths
    }

    private static let storePath = "Conduck/Services/PendingRetryStore.swift"

    /// Call text with every run of whitespace collapsed to one space and the
    /// space after an opening parenthesis removed, so a call broken across lines
    /// is matched by the same needle as a call written on one. Without it a
    /// reformat — the kind an editor does silently — retires the census.
    private static func callText(_ source: String) -> String {
        source
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .replacingOccurrences(of: "( ", with: "(")
    }

    private static func metadata(
        at createdAt: Date = Date(),
        destination: PendingRetryDestination = .chat,
        lastErrorCode: Int? = nil,
        publicationState: PendingRetryPublicationState? = nil
    ) -> PendingRetryMetadata {
        PendingRetryMetadata(
            id: UUID(),
            createdAt: createdAt,
            audioFileURL: URL(fileURLWithPath: "/dev/null"),
            preferredLanguage: nil,
            attemptCount: 1,
            lastErrorCode: lastErrorCode,
            destination: destination,
            transcript: nil,
            publicationState: publicationState
        )
    }
}
