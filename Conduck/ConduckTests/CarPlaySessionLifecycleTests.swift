// SPDX-License-Identifier: Apache-2.0

// CarPlay conversation picker, session ownership, and startup cancellation.
// The simulator cannot drive a real head unit. Check the pure decisions
// and the ordering around suspensions where a stale request might take
// over a new voice session.

import Observation
import XCTest
@testable import Conduck

// CarPlay is an iOS-only framework and both files under test are `#if os(iOS)`,
// so the whole case is — exactly as the CarPlay half of
// `HeadlessGatewayPreflightTests` is.
#if os(iOS)

final class CarPlaySessionLifecycleTests: XCTestCase {

    // MARK: - Picker budget

    func testTheStartFailureHintCostsExactlyOneOnTopOfRowZero() {
        let withoutHint = CarPlaySceneDelegate.recentRowBudget(
            maximumItemCount: 12, showsStartFailureHint: false
        )
        let withHint = CarPlaySceneDelegate.recentRowBudget(
            maximumItemCount: 12, showsStartFailureHint: true
        )
        XCTAssertEqual(withHint, withoutHint - 1,
                       "the one-shot hint occupies a row while it is shown, exactly as it did before")
        XCTAssertEqual(withoutHint, 11)
        XCTAssertEqual(withHint, 10)
    }

    /// The property the arithmetic exists for, stated as the framework states
    /// it: everything the first section draws, plus the recent list, fits —
    /// and fills. A budget can be wrong in BOTH directions, so the second
    /// assertion pins that no row is charged the list does not draw.
    func testTheFirstSectionAndTheRecentListAlwaysFitTheTemplateCeiling() {
        for ceiling in 0...16 {
            for hint in [false, true] {
                let recents = CarPlaySceneDelegate.recentRowBudget(
                    maximumItemCount: ceiling, showsStartFailureHint: hint
                )
                // Row 0 ("New voice chat") + the hint while shown. Nothing else.
                let fixedRows = 1 + (hint ? 1 : 0)
                XCTAssertGreaterThanOrEqual(recents, 0, "a budget is never negative")
                if ceiling >= fixedRows {
                    XCTAssertEqual(
                        fixedRows + recents, ceiling,
                        "ceiling \(ceiling), hint \(hint): the picker would be truncated or leave a row empty"
                    )
                }
            }
        }
    }

    func testATinyCeilingRefusesRecentsRatherThanGoingNegative() {
        XCTAssertEqual(CarPlaySceneDelegate.recentRowBudget(maximumItemCount: 2, showsStartFailureHint: false), 1)
        XCTAssertEqual(CarPlaySceneDelegate.recentRowBudget(maximumItemCount: 1, showsStartFailureHint: false), 0)
        XCTAssertEqual(CarPlaySceneDelegate.recentRowBudget(maximumItemCount: 1, showsStartFailureHint: true), 0)
        XCTAssertEqual(CarPlaySceneDelegate.recentRowBudget(maximumItemCount: 0, showsStartFailureHint: true), 0)
    }

    // MARK: - In-flight cancellation

    /// The token is registered with the uploader AT THE MINT, and released by a
    /// `defer` on the same scope.
    ///
    /// The cancel mark is bounded by age, and the oldest mark is normally an
    /// orphan — but it is also exactly the mark of the turn that has been
    /// suspended since before every other one started. On a long drive,
    /// `cancelClaimCeiling` later cancellations evicted the claim standing in
    /// front of an abandoned upload, and that turn resumed to find nothing and
    /// dispatched the transcript the driver had ended on. The registration is
    /// what tells the ceiling which marks are provably orphaned.
    ///
    /// AT THE MINT rather than at the `uploadConverse` call, because two
    /// suspensions (the file-lane revalidation and the outbox mint) and one
    /// executor hop sit between them — and `endSession` can cancel the token
    /// the instant it exists. The `defer` is what stops the registration
    /// leaking: dispatched, refused or thrown, the hop's exit retires the token.
    func testTheDispatchTokenIsHeldOpenFromTheMintUntilTheHopExits() throws {
        let source = Self.normalised(try Self.recordingServiceSource())
        let hop = try RefusalLaneSource.body(
            ofFunction: "startConverseHop", in: source, path: Self.recordingServicePath
        )
        XCTAssertTrue(
            hop.contains(
                "let dispatchTurnToken = Self.mintTurnToken() currentTurnToken = dispatchTurnToken "
                + "CarPlayConverseUploader.shared.beginPendingDispatch(turnToken: dispatchTurnToken) "
                + "defer { CarPlayConverseUploader.shared.endPendingDispatch(turnToken: dispatchTurnToken) }"
            ),
            "the minted token is not registered-and-released as one statement pair at the mint: unregistered, its cancel claim is an eviction candidate while the dispatch is still suspended; unreleased, the ceiling stops bounding the mark set at all"
        )
        // Exactly one of each, on the one scope that owns the token. A second
        // register with no matching release is the leak, and a second release is
        // a window with no protection in it.
        for call in ["beginPendingDispatch(", "endPendingDispatch("] {
            XCTAssertEqual(
                source.components(separatedBy: call).count - 1, 1,
                "`\(call)` is called from more than one place; the registration's lifetime is no longer the hop's"
            )
        }
    }

    /// `currentTurnToken` is `0` for this turn until the mint far below, so an
    /// End or a switch to Maps anywhere above it cancels NOTHING: `endSession`
    /// finds the sentinel, and the hop — parked in a gateway resolution, a
    /// conversation mint or the history assembly — resumes, mints a fresh token
    /// and dispatches a transcript the driver already abandoned.
    func testEverySuspensionInTheChatHopIsFollowedByAStalenessCheck() throws {
        let source = Self.normalised(try Self.recordingServiceSource())
        let hop = try RefusalLaneSource.body(
            ofFunction: "startConverseHop", in: source, path: Self.recordingServicePath
        )
        // Two shapes, and which one an exit uses is itself asserted below. The
        // bare form is for the suspensions ABOVE the user-turn append, where no
        // row exists yet; the settling form is for every one below it.
        let bareCheck = "guard isCurrentListen(attemptID) else { return }"
        let settlingCheck = "guard isCurrentListen(attemptID) else { await terminalizeAbandonedUserTurn(userRecord.id) return }"
        func hasCheck(_ range: Range<String.Index>) -> Bool {
            hop.range(of: bareCheck, range: range) != nil
                || hop.range(of: settlingCheck, range: range) != nil
        }

        // THE SCAN RUNS TO THE WIRE, not to the mint. The token was once
        // treated as the boundary — below it `endSession`'s cancel reaches the
        // uploader — but the uploader can only answer for the claim still
        // standing when its own recheck runs, and two suspensions separate the
        // mint from `uploadConverse`. Only the listen lineage covers those.
        let dispatch = try XCTUnwrap(
            hop.range(of: "CarPlayConverseUploader.shared.uploadConverse("),
            "the hop no longer dispatches here — update this guard rather than deleting it"
        )
        let mint = try XCTUnwrap(
            hop.range(of: "currentTurnToken = dispatchTurnToken"),
            "the turn token is no longer minted here, so this guard has no boundary to scan to"
        )
        XCTAssertTrue(mint.lowerBound < dispatch.lowerBound, "the mint sits above the dispatch")

        let suspensions = [
            "ConversationStore.shared.fetchConversation(id: existing)",
            "remoteAgentSnapshot(forConversationBackend: rawBackend ?? \"\")",
            "SettingsManager.shared.resolveDefaultGateway()",
            "SettingsManager.shared.gatewayBadgeRoster()",
            "remoteAgentSnapshot(for: defaultRef)",
            "ConversationStore.shared.createConversation(",
            "ConversationStore.shared.appendMessage(",
            "let fileTransferLane = await SettingsManager.shared .fileTransferReadySnapshot(for: snapshot.ref)",
            "ConversationHistoryAssembler.assemble(",
            // Post-mint, and the two the token cannot cover.
            "let revalidated = await SettingsManager.shared .fileTransferReadySnapshot(for: snapshot.ref)",
            "BackgroundFileTransfer.mintOutboxKey("
        ]
        var cursor = hop.startIndex
        for (index, call) in suspensions.enumerated() {
            let await_ = try XCTUnwrap(
                hop.range(of: call, range: cursor..<dispatch.lowerBound),
                "`startConverseHop` no longer suspends on `\(call)` in this order — update this guard rather than deleting it"
            )
            let end = index + 1 < suspensions.count
                ? (hop.range(of: suspensions[index + 1], range: await_.upperBound..<dispatch.lowerBound)?.lowerBound
                   ?? dispatch.lowerBound)
                : dispatch.lowerBound
            XCTAssertTrue(
                hasCheck(await_.upperBound..<end),
                "The hop does not recheck after \(call). A resumed hop could dispatch an abandoned transcript."
            )
            cursor = await_.upperBound
        }

        // THE ROW SETTLES ON EVERY ABANDONMENT BELOW THE APPEND. `sending` has
        // one writer — the uploader — so an exit above `uploadConverse` creates
        // no task and nothing ever flips it: the phone renders an unresolved
        // send with no Retry until the next launch's sweep, which is a repair
        // and not a settlement.
        let append = try XCTUnwrap(hop.range(of: "ConversationStore.shared.appendMessage("))
        XCTAssertNil(
            hop.range(of: bareCheck, range: append.upperBound..<dispatch.lowerBound),
            "an abandonment exit below the append still returns without settling the user turn it wrote"
        )
        XCTAssertGreaterThanOrEqual(
            hop.components(separatedBy: settlingCheck).count - 1, 4,
            "the settling exits below the append have thinned out — the scanner is probably broken"
        )
        // And the catch-all settles it too, ABOVE its own staleness fork, so the
        // spoken arm leaves a Retry chip as surely as the silent one.
        let generic = try XCTUnwrap(hop.range(of: "} catch {"))
        let settleInCatch = try XCTUnwrap(
            hop.range(of: "await terminalizeAbandonedUserTurn(appendedUserMessageID)",
                      range: generic.upperBound..<hop.endIndex),
            "a throw above the uploader leaves the appended turn reading `sending` forever"
        )
        let staleFork = try XCTUnwrap(
            hop.range(of: bareCheck, range: generic.upperBound..<hop.endIndex),
            "the catch-all no longer forks on staleness — update this guard"
        )
        XCTAssertTrue(
            settleInCatch.lowerBound < staleFork.lowerBound,
            "the settlement sits below the staleness fork, so a throw on a LIVE listen still leaves the row unresolved"
        )

        // The two snapshot refusals are HOISTED out of their `guard let` for
        // this reason alone: the check has to sit between the suspension and the
        // `endSession` / `speakErrorAndEnd` it guards, not after it.
        for hoisted in ["boundSnapshot", "defaultSnapshot"] {
            let resolved = try XCTUnwrap(
                hop.range(of: "let \(hoisted) = await"),
                "`\(hoisted)` is back inside its `guard let`, so its refusal runs before anything asks whose session this is"
            )
            let refusal = try XCTUnwrap(
                hop.range(of: "guard let resolved = \(hoisted) else",
                          range: resolved.upperBound..<hop.endIndex),
                "`\(hoisted)` no longer feeds a refusal — update this guard"
            )
            XCTAssertNotNil(
                hop.range(of: bareCheck, range: resolved.upperBound..<refusal.lowerBound),
                "the `\(hoisted)` refusal speaks over — and ends — whatever session replaced this one"
            )
        }

        // A THROW landing on a dead listen takes the same exit. `speakErrorAndEnd`
        // ends whatever session is live, with a chat's failure line.
        let spoken = try XCTUnwrap(
            hop.range(of: "speakErrorAndEnd(mapped", range: generic.upperBound..<hop.endIndex),
            "the catch-all no longer speaks — update this guard"
        )
        XCTAssertTrue(
            staleFork.lowerBound < spoken.lowerBound,
            "An old failure can end the session that replaced it."
        )

        // THE SETTLEMENT ITSELF, whole. Every assertion above pins WHERE the
        // call sits; none of them can see what it stores, and the value is the
        // whole point: `sending` has exactly one writer — the uploader's
        // delegate — so a hop that never created a task leaves the row unsettled
        // forever, with no Retry chip in the iPhone thread until the next
        // launch's sweep. Writing `"sending"` here satisfies every ordering
        // check above and settles nothing.
        XCTAssertEqual(
            Self.closedBody(try RefusalLaneSource.body(
                ofFunction: "terminalizeAbandonedUserTurn", in: source, path: Self.recordingServicePath
            )),
            "await ConversationStore.shared.markPendingUserTurn(messageID: messageID, to: \"failed\")",
            "the abandoned user turn is settled to something other than `failed` — the row keeps reading as an unresolved send and the driver never gets a Retry"
        )

        // The lineage has to reach the hop at all.
        let process = try RefusalLaneSource.body(
            ofFunction: "processRecording", in: source, path: Self.recordingServicePath
        )
        XCTAssertTrue(
            process.contains("startConverseHop(transcript: transcript, attemptID: attemptID)"),
            "the hop is called without the listen id, so none of the checks above can be asked"
        )
    }

    // MARK: - Startup feedback

    /// The hint only becomes visible if something REFRESHES the picker, and a
    /// startup failure has nothing to refresh it with: the listen never reached
    /// `.recording`, so `endSession`'s closing `state = .idle` is an equal
    /// assignment and `@Observable` publishes nothing for it — no observation,
    /// no dismiss, no refresh. The driver is then parked on a Listening modal
    /// over a dead session whose "End" button is already a no-op (`endSession`
    /// guards on `sessionActive`), with the car audio session never freed in a
    /// dismiss completion. So the end has to TELL the scene, and the scene has
    /// to run the transition itself.
    func testASilentStartupFailureEndsTheSessionAndThenDrivesTheSceneItself() throws {
        let service = try Self.recordingServiceSource()
        let terminal = try RefusalLaneSource.body(
            ofFunction: "endSilentlyAfterCaptureStartFailure", in: service, path: Self.recordingServicePath
        )
        XCTAssertTrue(
            terminal.contains("guard sessionActive else { return }"),
            "a start that lost its session mid-await must not accuse the microphone of the driver's own End"
        )
        let end = try XCTUnwrap(
            terminal.range(of: "endSession(speak: nil)"),
            "the failure still ends the session silently — no TTS over a wedged audio session"
        )
        let notify = try XCTUnwrap(
            terminal.range(of: "onCaptureStartFailed?()"),
            "the scene is told explicitly, because the state assignment tells it nothing"
        )
        XCTAssertTrue(
            end.lowerBound < notify.lowerBound,
            "the scene is notified AFTER the teardown, so what it dismisses is a session already torn down"
        )

        // Every pre-`.recording` exit goes through that terminal. One left
        // ending on its own is one stuck Listening modal.
        let listen = try RefusalLaneSource.body(
            ofFunction: "startListening", in: service, path: Self.recordingServicePath
        )
        XCTAssertFalse(
            listen.contains("endSession(speak: nil)"),
            "a startup failure that ends the session directly leaves the voice modal up with nothing to dismiss it"
        )
        XCTAssertFalse(
            listen.contains("onCaptureStartFailed?()"),
            "the hint and the end belong to the same terminal; raised before the teardown it cannot dismiss anything"
        )
        XCTAssertEqual(
            listen.components(separatedBy: "endSilentlyAfterCaptureStartFailure()").count - 1, 4,
            "the four exits that fail before the `.recording` commit: activation, capture file, VAD start, engine retries"
        )

        // The scene half: the handler is the missing transition, not just a flag.
        let scene = try Self.sceneDelegateSource()
        let handler = try RefusalLaneSource.trailingClosure(
            after: "service.onCaptureStartFailed =", in: scene, path: Self.sceneDelegatePath
        )
        let flag = try XCTUnwrap(
            handler.range(of: "oneShotStartFailureHint = true"),
            "the hint flag is what the refresh below renders"
        )
        let apply = try XCTUnwrap(
            handler.range(of: "applyState("),
            "setting a flag nothing repaints is exactly the silent failure this lane had"
        )
        XCTAssertTrue(
            flag.lowerBound < apply.lowerBound,
            "the refresh has to run with the flag already set, or it repaints the picker without the hint"
        )
        // `applyState(.idle)` is dismiss-then-refresh; both halves matter (the
        // dismiss completion is where the car audio session is freed).
        let idleArm = try RefusalLaneSource.body(
            ofFunction: "applyState", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(idleArm.contains("ensureVoiceDismissed(animated: animated)"))
        XCTAssertTrue(idleArm.contains("refreshPicker()"))
    }

    // MARK: - One session start at a time

    /// The rule, as the two pure answers the scene asks it for.
    ///
    /// `mayClaim` is the synchronous door: exactly ONE of its eight states may
    /// start a session. `isLive` is what every suspension re-asks, and each of
    /// its six protections is a different way a start can be overtaken between
    /// the row tap and the engine — so each is flipped on its own, and a
    /// constant answer fails whichever direction it is constant in.
    func testTheStartGateAdmitsOneClaimAndOnlyTheLiveOne() throws {
        var admitted: [[Bool]] = []
        for isIdle in [false, true] {
            for sessionActive in [false, true] {
                for claimHeld in [false, true] {
                    if CarPlayStartGate.mayClaim(isIdle: isIdle,
                                                 sessionActive: sessionActive,
                                                 claimHeld: claimHeld) {
                        admitted.append([isIdle, sessionActive, claimHeld])
                    }
                }
            }
        }
        XCTAssertEqual(
            admitted, [[true, false, false]],
            "exactly one of the eight states may claim a start: idle, no live session, no claim already held"
        )

        // EXHAUSTED, exactly as `mayClaim` is, and for a reason one-at-a-time
        // flips cannot cover: a conjunction can be replaced by a relation that
        // agrees with every fixture and still admits a state no fixture names.
        // `controllerAttached && sceneActive` rewritten as
        // `(controllerAttached == sceneActive)` answers the same for all three
        // cases the list below reaches — and yes for BOTH-false, a start
        // resuming with no controller and the driver in Maps.
        var liveStates: [[Bool]] = []
        for claimMatches in [false, true] {
            for serviceIsCurrent in [false, true] {
                for controllerAttached in [false, true] {
                    for sceneActive in [false, true] {
                        for isIdle in [false, true] {
                            for sessionActive in [false, true] {
                                guard CarPlayStartGate.isLive(
                                    claimSerial: claimMatches ? 7 : 8,
                                    serial: 7,
                                    serviceIsCurrent: serviceIsCurrent,
                                    controllerAttached: controllerAttached,
                                    sceneActive: sceneActive,
                                    isIdle: isIdle,
                                    sessionActive: sessionActive
                                ) else { continue }
                                liveStates.append([claimMatches, serviceIsCurrent,
                                                   controllerAttached, sceneActive,
                                                   isIdle, sessionActive])
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(
            liveStates, [[true, true, true, true, true, false]],
            "exactly one of the 64 states may still act: this claim, this service, a controller attached, the scene foreground, still idle, no session begun"
        )
        // …and the claim serial is not a Boolean, so its third state is asked
        // separately: no claim held at all must never read as this one.
        XCTAssertFalse(
            CarPlayStartGate.isLive(claimSerial: nil, serial: 7, serviceIsCurrent: true,
                                    controllerAttached: true, sceneActive: true,
                                    isIdle: true, sessionActive: false),
            "a released claim reads as live, so a start cancelled by End still reaches the engine"
        )

        let protections: [(String, Bool)] = [
            ("the claim was released or replaced",
             CarPlayStartGate.isLive(claimSerial: 8, serial: 7, serviceIsCurrent: true,
                                     controllerAttached: true, sceneActive: true,
                                     isIdle: true, sessionActive: false)),
            ("no claim is held at all",
             CarPlayStartGate.isLive(claimSerial: nil, serial: 7, serviceIsCurrent: true,
                                     controllerAttached: true, sceneActive: true,
                                     isIdle: true, sessionActive: false)),
            ("the connection was torn down and rebuilt",
             CarPlayStartGate.isLive(claimSerial: 7, serial: 7, serviceIsCurrent: false,
                                     controllerAttached: true, sceneActive: true,
                                     isIdle: true, sessionActive: false)),
            ("the interface controller went away",
             CarPlayStartGate.isLive(claimSerial: 7, serial: 7, serviceIsCurrent: true,
                                     controllerAttached: false, sceneActive: true,
                                     isIdle: true, sessionActive: false)),
            ("the driver switched to Maps",
             CarPlayStartGate.isLive(claimSerial: 7, serial: 7, serviceIsCurrent: true,
                                     controllerAttached: true, sceneActive: false,
                                     isIdle: true, sessionActive: false)),
            ("the service is no longer idle",
             CarPlayStartGate.isLive(claimSerial: 7, serial: 7, serviceIsCurrent: true,
                                     controllerAttached: true, sceneActive: true,
                                     isIdle: false, sessionActive: false)),
            ("a session already began",
             CarPlayStartGate.isLive(claimSerial: 7, serial: 7, serviceIsCurrent: true,
                                     controllerAttached: true, sceneActive: true,
                                     isIdle: true, sessionActive: true))
        ]
        for (reason, live) in protections {
            XCTAssertFalse(live, "A start survives after \(reason)")
        }
    }

    /// The three methods that ASK the pure gate, pinned WHOLE.
    ///
    /// A correct rule reached through a lying caller is not a protection, and
    /// the caller is the half no assertion about `CarPlayStartGate` can see:
    /// `claimStart` can pass `claimHeld: false` and admit a second start under
    /// the first, `startIsLive` can append `|| true` to the answer, and
    /// `releaseStart` can drop `refreshPicker()` and strand a refresh that was
    /// retained under the claim. Each of the three is short enough to be its own
    /// contract, so the contract is the whole body — a `contains` on any part of
    /// it admits all three mutations with the searched text still in place.
    ///
    /// The starters themselves are private, need a live `CPInterfaceController`,
    /// and cannot be exercised from the simulator suite; this is what stands in
    /// for that, and it fails on any edit — which is the intent. If a change here
    /// is deliberate, restate the body.
    func testTheGateIsAskedHonestly() throws {
        let scene = Self.normalised(try Self.sceneDelegateSource())
        let expected: [(String, String, String)] = [
            (
                "claimStart",
                "guard service === recordingService else { return nil } var isIdle = false if case .idle = service.state { isIdle = true } guard CarPlayStartGate.mayClaim( isIdle: isIdle, sessionActive: service.sessionActive, claimHeld: pendingStart != nil ) else { return nil } startClaimSerial &+= 1 pendingStart = startClaimSerial oneShotStartFailureHint = false return startClaimSerial",
                "the claim is taken on terms the gate never sees — `claimHeld: false` admits a second start under the one already in its pre-flight, and a hint left unconsumed re-appears over the row the driver just tapped"
            ),
            (
                "startIsLive",
                "var isIdle = false if case .idle = service.state { isIdle = true } return CarPlayStartGate.isLive( claimSerial: pendingStart, serial: serial, serviceIsCurrent: service === recordingService, controllerAttached: interfaceController != nil, sceneActive: service.isSceneActive, isIdle: isIdle, sessionActive: service.sessionActive )",
                "the re-validation no longer forwards the live state, or no longer forwards ONLY it — an invalidated start reaches the engine with every call site still reading correctly"
            ),
            (
                "releaseStart",
                "guard pendingStart == serial else { return } pendingStart = nil if pickerRefreshPending, recordingService?.sessionActive != true { refreshPicker() }",
                "releasing the claim no longer drains the refresh it was holding — a start that never began leaves the picker painted as it was before the tap"
            )
        ]
        for (name, body, why) in expected {
            let actual = Self.closedBody(try RefusalLaneSource.body(
                ofFunction: name, in: scene, path: Self.sceneDelegatePath
            ))
            XCTAssertEqual(actual, body, "`\(name)`: \(why)")
        }
    }

    /// A second tap can otherwise start a different conversation during
    /// gateway preflight, before the voice modal is even on screen.
    func testEverySessionStartClaimsBeforeItSuspendsAndRevalidatesBeforeItBegins() throws {
        let scene = Self.normalised(try Self.sceneDelegateSource())
        let chat = try RefusalLaneSource.body(
            ofFunction: "startSession", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(
            chat.trimmingCharacters(in: .whitespaces).hasPrefix("guard let serial = claimStart("),
            "Claim before scheduling any asynchronous checks."
        )
        // Every preflight suspension must revalidate before a side effect.
        for anchor in [
            "effectiveCarPlayRef()",
            "fetchConversation(id: conversationID)",
            "remoteAgentSnapshot(forConversationBackend: bound?.backend ?? \"\")",
            "newChatPickerSnapshot()"
        ] {
            let anchored = try XCTUnwrap(chat.range(of: anchor),
                                         "the pre-flight no longer awaits `\(anchor)` — update this guard")
            let tail = chat[anchored.upperBound...]
            let check = try XCTUnwrap(
                tail.range(of: "startIsLive(serial"),
                "nothing re-validates the claim after `\(anchor)`; a disconnect or an End under it still reaches the engine"
            )
            XCTAssertEqual(
                tail[..<check.lowerBound].trimmingCharacters(in: .whitespaces), "guard self.",
                "the re-validation after `\(anchor)` is not the next statement — whatever runs before it runs on a dead claim"
            )
        }
        XCTAssertTrue(
            chat.contains("defer { if !handedToPresent { self.releaseStart(serial) } }"),
            "the pre-flight's early returns — missing token, chooser repair, nothing set up — leak the claim, and no row starts anything again this drive"
        )

        // The modal completion must revalidate the claim before starting.
        let completion = try RefusalLaneSource.trailingClosure(
            after: "ensureVoicePresented(", in: chat, path: Self.sceneDelegatePath
        )
        let revalidate = try XCTUnwrap(
            completion.range(of: "startIsLive(serial"),
            "startSession's present completion begins a session without re-asking whether the claim is still live"
        )
        let releaseOnRefusal = try XCTUnwrap(
            completion.range(of: "releaseStart(serial)", range: revalidate.upperBound..<completion.endIndex),
            "startSession's refused start never releases its claim"
        )
        // The refusal arm itself, brace-matched: a `presented` dropped from
        // the guard, a missing `return`, or a dismiss issued on connection
        // identity alone all fail HERE rather than passing a whole-closure
        // token search.
        let refusalArm = try RefusalLaneSource.trailingClosure(
            after: "guard presented, self.startIsLive(serial, service: service) else",
            in: completion, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(
            refusalArm.contains("releaseStart(serial)"),
            "startSession's refusal arm no longer releases the claim"
        )
        XCTAssertTrue(
            refusalArm.contains("dismissModalLeftOverBy(refusedStart: service)"),
            "startSession's refused start dismisses on connection identity alone — a completion delayed past a backgrounding tears down the NEWER capture and deletes its recording"
        )
        XCTAssertTrue(
            refusalArm.trimmingCharacters(in: .whitespaces).hasSuffix("return }"),
            "startSession's refusal arm falls through into the start it just refused"
        )
        let dismiss = try XCTUnwrap(
            completion.range(of: "dismissModalLeftOverBy(", range: releaseOnRefusal.upperBound..<completion.endIndex),
            "startSession leaves a Listening modal up over no session when the start is refused"
        )
        let begin = try XCTUnwrap(
            completion.range(of: "beginSession(", range: dismiss.upperBound..<completion.endIndex),
            "startSession's `beginSession` no longer sits inside the present completion (g1)"
        )
        XCTAssertNotNil(
            completion.range(of: "releaseStart(serial)", range: begin.upperBound..<completion.endIndex),
            "startSession holds its claim after the session began; nothing releases it and the picker never repaints"
        )

        // `ensureVoicePresented` answers whether a modal is actually up, and a
        // present belonging to a torn-down connection answers for nobody.
        let present = try RefusalLaneSource.body(
            ofFunction: "ensureVoicePresented", in: scene, path: Self.sceneDelegatePath
        )
        // The two false answers, each in ITS OWN brace-matched arm. A count
        // over the whole function was satisfied by the missing-self and
        // stale-controller branches alone, so deleting both of these was
        // invisible.
        for (arm, why) in [
            ("guard let controller = interfaceController else",
             "with no interface controller there is no modal, and a caller told “presented” records behind the picker"),
            ("guard success else",
             "a FAILED present must tell its caller no modal is up — that answer is what stops `beginSession()`")
        ] {
            let branch = try RefusalLaneSource.trailingClosure(
                after: arm, in: present, path: Self.sceneDelegatePath
            )
            XCTAssertTrue(branch.contains("completion?(false)"), why)
        }
        XCTAssertTrue(
            present.contains("interfaceController === controller"),
            "a present from the previous connection flips this connection's modal flag"
        )
        let dismissed = try RefusalLaneSource.body(
            ofFunction: "ensureVoiceDismissed", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(
            dismissed.contains("interfaceController === controller"),
            "a dismiss from the previous connection frees the NEW connection's audio route out from under a live session"
        )
        // …and a dismiss OVERTAKEN on this one: a start claimed and presented
        // while this dismiss was in flight owns the modal and the car radio now.
        let deactivate = try XCTUnwrap(
            dismissed.range(of: "deactivateAudioSession()"),
            "the dismiss completion is where the car radio is freed"
        )
        let overtaken = dismissed[..<deactivate.lowerBound]
        XCTAssertTrue(
            overtaken.contains("!self.isVoicePresented"),
            "a stale dismiss completion frees the route under a modal that has since been re-presented — cutting the new capture and its spoken acknowledgement"
        )
        XCTAssertTrue(
            overtaken.contains("sessionActive != true"),
            "a stale dismiss completion deactivates audio under a LIVE session"
        )

        // The claim's own identity, asserted at the two sites the pure gate
        // cannot see: `startIsLive` must ask about the STORED claim (passing
        // `claimSerial: serial` makes every gate answer yes), and `releaseStart`
        // must actually drop it.
        let live = try RefusalLaneSource.body(
            ofFunction: "startIsLive", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(
            live.contains("claimSerial: pendingStart"),
            "`startIsLive` no longer compares against the STORED claim, so a start invalidated by backgrounding resumes underneath a later one"
        )
        let releaseBody = try RefusalLaneSource.body(
            ofFunction: "releaseStart", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(
            releaseBody.contains("guard pendingStart == serial else { return }"),
            "`releaseStart` no longer releases BY SERIAL: a stale completion clears the claim the live start is holding"
        )
        XCTAssertTrue(
            releaseBody.contains("pendingStart = nil"),
            "`releaseStart` releases nothing, so the first refused start shuts every row for the rest of the drive"
        )

        // A modal left standing by a REFUSED start is dismissed only when it
        // belongs to nobody.
        let leftOver = try RefusalLaneSource.body(
            ofFunction: "dismissModalLeftOverBy", in: scene, path: Self.sceneDelegatePath
        )
        // THE WHOLE HELPER, not its three tokens. Every one of them survives
        // `… || true` appended to the last condition, and the dismiss then runs
        // for a modal that belongs to a LIVE start: `templateDidDisappear` ends
        // that session and deletes its partial recording. Three lines is its own
        // contract; if a change here is deliberate, restate the body.
        XCTAssertEqual(
            Self.closedBody(leftOver),
            "guard service === recordingService, pendingStart == nil, !service.sessionActive else { return } ensureVoiceDismissed(animated: true)",
            "the refused-start cleanup no longer dismisses ONLY a modal that belongs to nobody — a stale service, a later start's claim or a live session behind it each turn this into a teardown of someone else's capture"
        )

        // The two places the driver cancels a start that has no session yet.
        let endButton = try RefusalLaneSource.trailingClosure(
            after: "CPBarButton(title: String(localized: \"End\", bundle: AppLocalization.bundle, locale: AppLocalization.locale))", in: scene, path: Self.sceneDelegatePath
        )
        let endCancel = try XCTUnwrap(
            endButton.range(of: "cancelPendingStart(for: service)"),
            "“End” pressed while a start is still inside its present completion ends nothing — `endSession` returns on its `sessionActive` guard — and the completion records anyway"
        )
        XCTAssertNotNil(
            endButton.range(of: "endFromButton()", range: endCancel.upperBound..<endButton.endIndex),
            "the claim must be dropped BEFORE the end, or the completion can still slip through"
        )
        let disappeared = try RefusalLaneSource.body(
            ofFunction: "templateDidDisappear", in: scene, path: Self.sceneDelegatePath
        )
        let disappearCancel = try XCTUnwrap(
            disappeared.range(of: "cancelPendingStart(for: service)"),
            "a modal dismissed before its present completion leaves the claim alive, and the completion starts recording behind the picker"
        )
        let sessionGuard = try XCTUnwrap(
            disappeared.range(of: "guard service.sessionActive else { return }"),
            "the session-teardown guard is where this function returns on a start that has no session yet"
        )
        XCTAssertTrue(
            disappearCancel.lowerBound < sessionGuard.lowerBound,
            "the claim is invalidated below the `sessionActive` guard — the one case that returns before reaching it"
        )
        let cancelBody = try RefusalLaneSource.body(
            ofFunction: "cancelPendingStart", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(
            cancelBody.contains("releaseStart("),
            "the cancellation clears the claim without draining a refresh retained under it, so the picker stays stale"
        )
        XCTAssertTrue(
            cancelBody.contains("service === recordingService"),
            "a stale connection's End cancels the LIVE connection's claim"
        )

        // A claim cannot outlive the foreground or the connection.
        for lifecycle in ["sceneWillResignActive", "disconnectCleanup"] {
            let body = try RefusalLaneSource.body(
                ofFunction: lifecycle, in: scene, path: Self.sceneDelegatePath
            )
            XCTAssertTrue(
                body.contains("pendingStart = nil"),
                "`\(lifecycle)` leaves a claim behind: a start suspended in its pre-flight begins over Maps, or holds the next connection's door shut"
            )
        }
        let didConnect = try RefusalLaneSource.body(
            ofFunction: "templateApplicationScene", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(
            didConnect.contains("disconnectCleanup()"),
            "`didConnect`'s stale-service path runs its own partial teardown instead of the shared one, so a hard drop hands this connection the previous one's claim and refresh latch"
        )

        // The two surfaces that act on a claim-free scene.
        let chooser = try RefusalLaneSource.body(
            ofFunction: "presentGatewayChooser", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(chooser.contains("service === self.recordingService"),
                      "a chooser pick that lands after a reconnect re-points a drive that no longer exists")
        XCTAssertTrue(chooser.contains("pendingStart == nil"),
                      "a chooser pick under a claimed start re-aims a session already starting")

        // The refresh computes first and gates ONCE, and a refusal is retained.
        let picker = try RefusalLaneSource.body(
            ofFunction: "refreshPicker", in: scene, path: Self.sceneDelegatePath
        )
        let lastAwait = try XCTUnwrap(picker.range(of: "await ", options: .backwards))
        let firstPaint = try XCTUnwrap(
            picker.range(of: "leadingNavigationBarButtons"),
            "the nav-bar buttons are the first template mutation the async half makes"
        )
        XCTAssertTrue(
            lastAwait.lowerBound < firstPaint.lowerBound,
            "the refresh still suspends after it has started painting: a refusal lands between two mutations"
        )
        let gate = picker[lastAwait.upperBound..<firstPaint.lowerBound]
        XCTAssertEqual(
            gate.components(separatedBy: "pickerRefreshPending = true").count - 1, 1,
            "the async half must gate exactly once, after the last read and before the first mutation"
        )
        // THE WHOLE GUARD, not a count of the retentions inside it. Deleting one
        // of its four conditions leaves the single `pickerRefreshPending = true`
        // exactly where it was: without `self.pendingStart == nil` the refresh
        // repaints the list root under a CLAIMED start — the repaint the claim
        // exists to defer, and repainting the root under a presented voice modal
        // is a known CarPlay assertion source.
        XCTAssertTrue(
            gate.contains(
                "guard service === self.recordingService, template === self.listTemplate, "
                + "self.pendingStart == nil, !service.sessionActive else { self.pickerRefreshPending = true return }"
            ),
            "the refresh's one gate no longer asks all four questions — a stale service, a stale template, a claimed start or a live session each let it paint over somebody else's screen"
        )
        XCTAssertTrue(
            releaseBody.contains("pickerRefreshPending"),
            "a refresh refused for a held claim is dropped: a start that never began leaves a stale picker for the rest of the drive"
        )

        // The notification path RETAINS under a claim (nothing else will repaint
        // if the start is then refused) and still DROPS mid-session (the
        // session's own teardown refreshes on the way out).
        let observer = try RefusalLaneSource.body(
            ofFunction: "observeConversations", in: scene, path: Self.sceneDelegatePath
        )
        let claimGate = try XCTUnwrap(
            observer.range(of: "pendingStart == nil"),
            "the notification handler no longer gates on a held claim"
        )
        XCTAssertFalse(
            observer[..<claimGate.lowerBound].contains("pickerRefreshPending"),
            "the mid-session ask is retained too — but the session's own teardown already refreshes, so this queues a second repaint"
        )
        let retained = try XCTUnwrap(
            observer.range(of: "pickerRefreshPending = true", range: claimGate.upperBound..<observer.endIndex),
            "a conversation change arriving under a claimed start is DROPPED: `releaseStart` finds nothing to drain, and a refused start leaves the Recent list stale for the rest of the drive"
        )
        XCTAssertNotNil(
            observer.range(of: "refreshPicker()", range: retained.upperBound..<observer.endIndex),
            "the handler retains the ask but no longer refreshes when nothing is claimed"
        )
    }

    /// "End" pressed while the microphone is still starting still clears the
    /// screen and still gives the car its radio back.
    ///
    /// `beginSession` flips `sessionActive` and leaves `state`
    /// alone; the listen does not reach `.recording` until the commit far below
    /// the cold-route settle and the VAD model load. End inside that window
    /// therefore ends a REAL session whose `state` never moved, so
    /// `endSession`'s closing `state = .idle` is an equal assignment — and the
    /// case below proves what `@Observable` does with one of those. The
    /// observer never fires, so nothing dismisses the Listening modal and the
    /// dismiss completion that frees the car radio never runs; the driver is
    /// left on a "Listening" screen whose "End" is already a no-op, over a
    /// session that is dead, with the audio route still held. The abandoned
    /// startup supplies no signal either — it discards its engine and returns.
    func testEndDuringMicrophoneStartupStillClearsTheScreenAndFreesTheCar() throws {
        // THE PREMISE, executed. Everything else here is a source pin, and a
        // source pin for a reason nobody can check is folklore: if Observation
        // ever starts publishing equal assignments, this fails first and says
        // the hand-driven transition below is now a second dismiss.
        //
        // ONE PROBE EACH, because an equal assignment also leaves its observer
        // ARMED — the same fact from the other side. Reusing one probe would let
        // the first registration fire again on the second measurement and report
        // two changes for one.
        let unchanged = EqualAssignmentProbe()
        let unchangedTally = EqualAssignmentProbe.Tally()
        withObservationTracking { _ = unchanged.value } onChange: { unchangedTally.count += 1 }
        unchanged.value = .idle
        XCTAssertEqual(
            unchangedTally.count, 0,
            "an equal assignment now publishes — `endSession`'s closing `state = .idle` reaches the scene on its own again, and the hand-driven transition below is a second dismiss"
        )
        let changed = EqualAssignmentProbe()
        let changedTally = EqualAssignmentProbe.Tally()
        withObservationTracking { _ = changed.value } onChange: { changedTally.count += 1 }
        changed.value = .recording
        XCTAssertEqual(changedTally.count, 1, "a real change must still publish, or this probe is measuring nothing")

        let scene = Self.normalised(try Self.sceneDelegateSource())
        // The End handler, WHOLE. Asking `state` after the end answers `.idle`
        // for every session there has ever been, so the question can only be
        // asked before it — and an ordering that a `contains` cannot see is
        // exactly what this pins.
        let endButton = Self.closedBody(try RefusalLaneSource.trailingClosure(
            after: "CPBarButton(title: String(localized: \"End\", bundle: AppLocalization.bundle, locale: AppLocalization.locale))", in: scene, path: Self.sceneDelegatePath
        ))
        XCTAssertEqual(
            endButton,
            "[weak self, weak service] _ in guard let service else { return } "
            + "self?.cancelPendingStart(for: service) "
            + "let startupNeverLeftIdle = service.state == .idle "
            + "service.endFromButton() "
            + "if startupNeverLeftIdle { self?.finishIdleEndTheObserverCannotDeliver(service: service) }",
            "“End” during the settle or the VAD load leaves the Listening modal up over a dead session and never frees the car radio"
        )
        // …and the transition it drives is the observer's own chokepoint, not a
        // second one that could drift from it.
        XCTAssertEqual(
            Self.closedBody(try RefusalLaneSource.body(
                ofFunction: "finishIdleEndTheObserverCannotDeliver", in: scene, path: Self.sceneDelegatePath
            )),
            "guard service === recordingService, service.state == .idle else { return } "
            + "applyState(service.state, service: service)",
            "the hand-driven end no longer runs the same `.idle` transition the observer would have — a stale service's End clears the live connection's screen, or a session that DID reach `.recording` is dismissed twice"
        )
        // The chokepoint itself still dismisses and repaints on `.idle`; without
        // this the pin above could be satisfied by an `applyState` that had
        // stopped doing either.
        let apply = try RefusalLaneSource.body(
            ofFunction: "applyState", in: scene, path: Self.sceneDelegatePath
        )
        let idleArm = try XCTUnwrap(
            apply.range(of: "case .idle:"),
            "the state chokepoint no longer has an `.idle` arm — update this guard"
        )
        let errorArm = try XCTUnwrap(
            apply.range(of: "case .error:", range: idleArm.upperBound..<apply.endIndex),
            "the `.idle` arm is no longer followed by `.error` — update this guard"
        )
        let idle = apply[idleArm.upperBound..<errorArm.lowerBound]
        XCTAssertTrue(
            idle.contains("ensureVoiceDismissed(animated: animated)"),
            "the `.idle` arm no longer dismisses the voice modal, so nothing frees the car radio on any end"
        )
        XCTAssertTrue(
            idle.contains("refreshPicker()"),
            "the `.idle` arm no longer repaints the picker, so every ended session leaves the list as it was"
        )
    }

    func testStartingAConversationRestoresTheMuteButtonBeforePresentation() throws {
        let scene = try Self.sceneDelegateSource()
        let chat = try RefusalLaneSource.body(
            ofFunction: "startSession", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(
            chat.contains("setMuteButton("),
            "the chat lane still repaints Mute before its present — a session that ended while muted left the button reading “Unmute”"
        )

        XCTAssertEqual(
            scene.components(separatedBy: "setMuteButton(").count - 1, 4,
            "Mute changed outside setup, session start or a driver tap."
        )
        for (owner, count) in [
            ("installVoiceTemplateButtons", 1),   // the once-per-connection install
            ("setMuteButton", 1),                 // its own re-assignment on a discrete tap
            ("startSession", 1)                   // the chat lane's repaint before its present
        ] {
            XCTAssertEqual(
                try RefusalLaneSource.body(
                    ofFunction: owner, in: scene, path: Self.sceneDelegatePath
                ).components(separatedBy: "setMuteButton(").count - 1,
                count,
                "`\(owner)` no longer holds its one Mute install — the census above now covers something else"
            )
        }
        XCTAssertEqual(scene.components(separatedBy: "trailingNavigationBarButtons").count - 1, 1)
    }

    func testTheChooserOnlyOverridesTheGatewayForThisDrive() throws {
        let scene = try Self.sceneDelegateSource()
        XCTAssertTrue(
            scene.contains("private var sessionDefaultRefOverride: RemoteAgentRef?"),
            "Each drive must select a configured gateway."
        )
        let chooser = try RefusalLaneSource.body(
            ofFunction: "presentGatewayChooser", in: scene, path: Self.sceneDelegatePath
        )
        XCTAssertTrue(chooser.contains("configured.map"),
                      "the chooser's rows are the configured gateways")
        XCTAssertTrue(chooser.contains("sessionDefaultRefOverride = ref"),
                      "picking a row is what sets this drive's gateway")
        XCTAssertFalse(chooser.contains("setDefaultRemoteAgentRef("))
        XCTAssertTrue(chooser.contains("if ref == current"))
        XCTAssertTrue(chooser.contains("popTemplate("))
        let picker = Self.normalised(try RefusalLaneSource.body(
            ofFunction: "refreshPicker", in: scene, path: Self.sceneDelegatePath
        ))
        XCTAssertTrue(picker.contains("self.startSession(service: service, conversationID: nil)"))
        XCTAssertTrue(picker.contains("self.startSession(service: service, conversationID: recent.id)"))
        XCTAssertTrue(picker.contains("detailText: CarPlayConversationLabel.relativeDate(recent.lastActivityAt, now: now)"))

        // Check every write to the drive's gateway, including disconnect.
        XCTAssertEqual(
            scene.components(separatedBy: "sessionDefaultRefOverride =").count - 1, 4,
            "a fifth writer of this drive's gateway; the census below no longer accounts for who re-points a drive"
        )
        for (owner, count) in [
            ("startSession", 2),          // adopt on `.proceed`, clear on `.chooseInstead`
            ("presentGatewayChooser", 1), // the gateway rows' pick
            ("disconnectCleanup", 1)      // the cable drops, the drive ends
        ] {
            XCTAssertEqual(
                try RefusalLaneSource.body(
                    ofFunction: owner, in: scene, path: Self.sceneDelegatePath
                ).components(separatedBy: "sessionDefaultRefOverride =").count - 1,
                count,
                "`\(owner)` no longer holds its \(count) write(s) of this drive's gateway — the census above now covers something else"
            )
        }

        XCTAssertEqual(
            Self.closedBody(try RefusalLaneSource.body(
                ofFunction: "effectiveCarPlayRef", in: Self.normalised(scene), path: Self.sceneDelegatePath
            )),
            "if let override = sessionDefaultRefOverride { return override } "
            + "return await SettingsManager.shared.defaultRemoteAgentRef()",
            "Use the drive's selection, then the phone's default."
        )
    }

    // MARK: - Listen ownership

    func testTheListenLineageAsksBothHalves() throws {
        let source = Self.normalised(try Self.recordingServiceSource())
        let body = Self.closedBody(try RefusalLaneSource.body(
            ofFunction: "isCurrentListen", in: source, path: Self.recordingServicePath
        ))
        XCTAssertEqual(
            body, "sessionActive && listenAttemptID == attemptID",
            "the lineage question answers for whatever session is live rather than for THIS listen — every `isCurrentListen(` search in this bundle still passes, and a superseded startup commits its engine onto its replacement"
        )
    }

    func testEachSpeechPreflightSuspensionRechecksSessionIdentity() throws {
        let source = Self.normalised(try Self.recordingServiceSource())
        let body = try RefusalLaneSource.body(
            ofFunction: "processRecording", in: source, path: Self.recordingServicePath
        )
        let check = "guard isCurrentListen(attemptID) else { endBackgroundTask() return }"

        let compression = try XCTUnwrap(
            body.range(of: "await AudioCompressor.compress(audioData)"),
            "the compression is no longer where the shared body suspends — update this guard"
        )
        try assertAskedUnconditionally(
            in: body, after: compression, is: check,
            "An old compression result must not end the current session."
        )

        // One after the key verdict, ABOVE every refusal it feeds.
        let readiness = try XCTUnwrap(
            body.range(of: "await STTKeyReadiness.resolve("),
            "the key verdict is no longer resolved here — update this guard"
        )
        let firstRefusal = try XCTUnwrap(
            body.range(of: "endSession(", range: readiness.upperBound..<body.endIndex),
            "the key verdict no longer feeds a refusal — update this guard"
        )
        XCTAssertNotNil(
            body.range(of: check, range: readiness.upperBound..<firstRefusal.lowerBound),
            "the key question suspends and the refusal below it speaks into whatever session is live"
        )
        try assertAskedUnconditionally(
            in: body, after: readiness, is: check,
            "A stale key check must not end the next session."
        )
    }

    /// `check` is the FIRST `guard` after `anchor`, and nothing between them
    /// opens a block.
    private func assertAskedUnconditionally(
        in body: String,
        after anchor: Range<String.Index>,
        is check: String,
        _ why: String
    ) throws {
        let tail = body[anchor.upperBound...]
        let next = try XCTUnwrap(tail.range(of: "guard "), why)
        XCTAssertTrue(String(tail[next.lowerBound...]).hasPrefix(check), why)
        XCTAssertFalse(tail[..<next.lowerBound].contains("{"), why)
    }

    /// A listen startup that was superseded may neither commit nor report.
    ///
    /// A new session can be waiting for a suspended VAD startup or engine
    /// retry to finish. A stale completion must release the latch without
    /// claiming the new session or ending its recording.
    func testASupersededListenStartupNeitherCommitsNorReports() throws {
        let source = Self.normalised(try Self.recordingServiceSource())
        let body = try RefusalLaneSource.body(
            ofFunction: "startListening", in: source, path: Self.recordingServicePath
        )

        // The generation is taken BEFORE the first suspension. Taken after one,
        // it would name whatever replaced this startup and answer "yes" to
        // every question below.
        let capture = try XCTUnwrap(
            body.range(of: "let attemptID = listenAttemptID"),
            "the startup no longer captures the generation it must carry"
        )
        // THE WHOLE ASSIGNMENT, with its neighbours. `listenAttemptID &+ 1`
        // reads as a prefix match of the search above and of every ordering
        // check below, while the startup carries an id it never owns: every
        // question it asks answers no, so it commits nothing, reports nothing
        // and hands the arming slot on to a session that is waiting for it.
        XCTAssertTrue(
            body.contains(
                "healthCollector = CapturePipelineHealthCollector() "
                + "let attemptID = listenAttemptID "
                + "var didActivateNow = false"
            ),
            "the startup captures something other than the lineage it just claimed — it then answers `no` to its own commit, its own failure report and its own hand-on"
        )
        let firstSuspension = try XCTUnwrap(
            body.range(of: "await "),
            "`startListening` no longer suspends; the scan is broken otherwise"
        )
        XCTAssertTrue(
            capture.lowerBound < firstSuspension.lowerBound,
            "the generation is captured after a suspension, so it names the startup that replaced this one"
        )
        let bump = try XCTUnwrap(body.range(of: "listenAttemptID &+= 1"))
        XCTAssertTrue(bump.lowerBound < capture.lowerBound,
                      "the capture reads the lineage before this startup has claimed it")

        // EVERY report of a start failure THAT CAN RESUME sits behind the
        // generation. A bare `sessionActive` here is the defect: the shared
        // terminal (`endSilentlyAfterCaptureStartFailure`) asks only that flag,
        // so it ends whichever session is live and paints the "Mic couldn't
        // start" hint over it. Scoped to reports that follow a suspension —
        // the audio-activation catch runs before this function has suspended at
        // all, and a generation check there would assert nothing.
        var searchFrom = body.startIndex
        var reports = 0
        var reportsAfterASuspension = 0
        while let report = body.range(
            of: "endSilentlyAfterCaptureStartFailure()", range: searchFrom..<body.endIndex
        ) {
            reports += 1
            searchFrom = report.upperBound
            guard let lastSuspension = body.range(
                of: "await ", options: .backwards, range: body.startIndex..<report.lowerBound
            ) else { continue }
            reportsAfterASuspension += 1
            XCTAssertNotNil(
                body.range(of: "isCurrentListen(attemptID)",
                           range: lastSuspension.upperBound..<report.lowerBound),
                "start-failure report #\(reports) resumes from a suspension and is raised without asking whether this startup is still the live one"
            )
        }
        XCTAssertGreaterThanOrEqual(
            reports, 4, "found \(reports) start-failure reports; the scanner is probably broken"
        )
        XCTAssertGreaterThanOrEqual(
            reportsAfterASuspension, 3,
            "no start-failure report follows a suspension; the scanner is probably broken"
        )

        // The COMMIT asks the generation, never the bare flag. This is the arm
        // that installs the engine and the detector.
        let commit = try XCTUnwrap(
            body.range(of: "guard isCurrentListen(attemptID) else { Self.log.info(\"CarPlay listen abort: startup superseded during engine start"),
            "the engine-start commit is guarded by `sessionActive` again — it would commit this startup onto the session that replaced it"
        )
        let engineStart = try XCTUnwrap(body.range(of: "await startCaptureEngineWithRetry("))
        let tap = try XCTUnwrap(
            body.range(of: "engineConfigChangeObserver =", range: commit.upperBound..<body.endIndex),
            "the commit no longer installs the reconfig observer — update this guard"
        )
        XCTAssertTrue(engineStart.lowerBound < commit.lowerBound && commit.lowerBound < tap.lowerBound,
                      "the commit guard no longer sits between the engine start and the state it commits")

        // And the arming slot is handed on, or the replacement session sits
        // there with End on the screen and a microphone that never started.
        XCTAssertGreaterThanOrEqual(
            body.components(separatedBy: "handOnArmingSlotAfterAbandonedStartup()").count - 1, 4,
            "a superseded startup disposes of its capture and keeps the arming latch; nothing re-arms the session that was turned away at it"
        )
        let handOn = try RefusalLaneSource.body(
            ofFunction: "handOnArmingSlotAfterAbandonedStartup", in: source, path: Self.recordingServicePath
        )
        // WHOLE, because both searches below survive a condition that is never
        // true: `if state == .recording { Task { … } }` keeps the guard, keeps
        // the task, and hands the arming slot to nobody — the replacement
        // session sits on a Listening screen with a microphone that never
        // started and an End button that ends it.
        XCTAssertEqual(
            Self.closedBody(handOn),
            "guard sessionActive, state == .idle else { return } "
            + "Self.log.info(\"CarPlay startup superseded — re-arming for the session that replaced it\") "
            + "Task { await startListening(isFollowUp: false) }",
            "the hand-on no longer unconditionally re-arms the live idle session waiting for the slot this startup abandoned"
        )
    }

    /// A present completion acts for ITS presentation and no other.
    ///
    /// Connection identity is not presentation identity: a start can be
    /// presented, cancelled by a backgrounding, and replaced by a second start
    /// on the SAME controller while the first `presentTemplate` callback is
    /// still outstanding. That callback used to pass the controller check and
    /// clear `isVoicePresented` — leaving a live modal behind a flag reading
    /// "nothing presented", which lets a later state change present a second
    /// time and makes `ensureVoiceDismissed` return at End without dismissing.
    func testAPresentCompletionActsOnlyForItsOwnPresentation() throws {
        let scene = Self.normalised(try Self.sceneDelegateSource())

        // The generation moves on EVERY write of the flag. A bump at each call
        // site instead would be opted out of by the ninth write somebody adds.
        XCTAssertTrue(
            scene.contains("private var isVoicePresented = false { didSet { presentationGeneration &+= 1 } }"),
            "the presentation flag no longer carries its generation, so a write from anywhere leaves stale callbacks looking current"
        )
        // …and NOTHING ELSE writes it. The `didSet` is not a guarantee on its
        // own: a `presentationGeneration = 0` before each flag write leaves the
        // bump in place, the declaration intact and every ordering assertion
        // below passing, while both presentations run as generation 1 and each
        // completion answers for the other. The counter is monotonic or it is
        // not an identity, so the only permitted write is the increment.
        // A CENSUS, not a regex. `presentationGeneration &= 0` before a flag
        // write is a plain-assignment pattern's blind spot, and so is every
        // other compound operator; the counter is monotonic or it is not an
        // identity, so the whole file is asked to name its four mentions.
        XCTAssertEqual(
            scene.components(separatedBy: "presentationGeneration").count - 1, 4,
            "the presentation generation is touched from a fifth place — a reset there makes two presentations share generation 1, and each completion then answers for the other"
        )
        for mention in [
            "private var presentationGeneration: UInt64 = 0",
            "didSet { presentationGeneration &+= 1 }",
            "let generation = presentationGeneration",
            "guard self.presentationGeneration == generation else"
        ] {
            XCTAssertTrue(
                scene.contains(mention),
                "`\(mention)` is gone — the census above now covers something else"
            )
        }
        XCTAssertEqual(
            scene.components(separatedBy: "presentationGeneration &+= 1").count - 1, 1,
            "the generation is bumped from more than one place; a second bump site is a second rule, and the one nobody updates is the one that lies"
        )

        let body = try RefusalLaneSource.body(
            ofFunction: "ensureVoicePresented", in: scene, path: Self.sceneDelegatePath
        )
        // Taken AFTER the write that owns this presentation, and before the
        // call. Taken before the write, it would be one behind from the start.
        let claim = try XCTUnwrap(body.range(of: "isVoicePresented = true"))
        let generation = try XCTUnwrap(
            body.range(of: "let generation = presentationGeneration", range: claim.upperBound..<body.endIndex),
            "the presentation takes no identity, so its completion cannot tell itself from the one that replaced it"
        )
        let present = try XCTUnwrap(
            body.range(of: "controller.presentTemplate(", range: generation.upperBound..<body.endIndex),
            "the generation is taken after the present — update this guard"
        )
        XCTAssertTrue(claim.lowerBound < generation.lowerBound && generation.lowerBound < present.lowerBound)

        // The guard sits ABOVE both arms, because both write presentation
        // state: the failure arm clears the flag, the success arm activates a
        // voice state on a template it may no longer own.
        let obsolete = try XCTUnwrap(
            body.range(of: "guard self.presentationGeneration == generation else { completion?(false) return }",
                       range: present.upperBound..<body.endIndex),
            "an obsolete present completion still changes presentation state — and answers its caller as though it were the live one"
        )
        let failureArm = try XCTUnwrap(
            body.range(of: "guard success else {", range: present.upperBound..<body.endIndex),
            "the completion no longer forks on `success` — update this guard"
        )
        let clearsFlag = try XCTUnwrap(
            body.range(of: "self.isVoicePresented = false", range: present.upperBound..<body.endIndex),
            "the failure arm no longer clears the flag — update this guard"
        )
        let activates = try XCTUnwrap(
            body.range(of: "activateVoiceControlState(withIdentifier: live)", range: present.upperBound..<body.endIndex),
            "the success arm no longer activates a live state — update this guard"
        )
        XCTAssertTrue(obsolete.lowerBound < failureArm.lowerBound,
                      "the identity check runs after the failure fork, so the flag is already cleared over somebody else's modal")
        XCTAssertTrue(obsolete.lowerBound < clearsFlag.lowerBound)
        XCTAssertTrue(obsolete.lowerBound < activates.lowerBound,
                      "the identity check runs after the success arm, so an obsolete present repaints the live modal's state")

        // The controller check stays: it answers a DIFFERENT question (a torn
        // -down connection), and neither subsumes the other.
        XCTAssertTrue(
            body.contains("guard self.interfaceController === controller else { completion?(false) return }"),
            "the connection-identity check is gone; a present from a previous connection answers for this one"
        )
    }

    // MARK: - Source access

    /// Whitespace-normalised source, for the guards that assert what FOLLOWS
    /// what: a wrapped call and a one-line call have to read identically, or
    /// these assertions fail on reformatting rather than on drift.
    private static func normalised(_ source: String) -> String {
        source.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// A function body without the `}` that closes it — `body(ofFunction:)`
    /// keeps that brace, and a whole-body pin is easier to read against the
    /// source when the statements are all there is.
    private static func closedBody(_ text: String) -> String {
        var body = text.trimmingCharacters(in: .whitespaces)
        if body.hasSuffix("}") { body.removeLast() }
        return body.trimmingCharacters(in: .whitespaces)
    }

    private static let recordingServicePath = "Conduck/CarPlay/CarPlayRecordingService.swift"
    private static let sceneDelegatePath = "Conduck/CarPlay/CarPlaySceneDelegate.swift"

    private static func recordingServiceSource() throws -> String {
        try RefusalLaneSource.source(at: recordingServicePath)
    }

    private static func sceneDelegateSource() throws -> String {
        try RefusalLaneSource.source(at: sceneDelegatePath)
    }
}

/// A two-case `@Observable` stand-in for `CarPlayRecordingService.state`, so
/// the one assumption every hand-driven `.idle` transition in the scene rests
/// on can be EXECUTED rather than asserted about in a comment: assigning the
/// value a property already holds publishes nothing to
/// `withObservationTracking`. The real service cannot stand in for it — it owns
/// an audio engine and a `CPVoiceControlTemplate` — and the assumption is
/// Observation's, not the service's.
@Observable final class EqualAssignmentProbe {
    enum Value: Equatable { case idle, recording }
    var value: Value = .idle

    /// A tally the observation callback can write to. `onChange` is `@Sendable`,
    /// so a captured local `var` cannot be mutated from it; the callback is
    /// delivered synchronously on the mutating thread, so there is nothing here
    /// to synchronise.
    final class Tally: @unchecked Sendable {
        var count = 0
    }
}

#endif
