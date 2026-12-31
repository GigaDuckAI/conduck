// SPDX-License-Identifier: Apache-2.0

// Conduck — watchOS unit-test target smoke test.
// Validates the ConduckWatchTests target compiles + runs on the watchOS
// Simulator. Real Watch-only contract tests live alongside this file.
import XCTest
@testable import ConduckWatch_Watch_App

final class ConduckWatchSmokeTests: XCTestCase {
    func testWatchTestTargetExecutes() {
        XCTAssertEqual(2 + 2, 4, "watchOS unit-test target is wired and executing on the watch simulator.")
    }

    /// The wrist mounts the conversation store alone.
    func testTheWatchBuildMountsTheCoreStoreAloneAndNoPayloadStore() async throws {
        let store = ConversationStore(inMemory: true)

        let mounted = try await store._mountedStoresForTesting()

        XCTAssertEqual(
            mounted.map(\.configuration), ["Core"],
            """
            Unexpected store configuration on watchOS: \(mounted.map(\.configuration))
            """
        )
    }
}

/// Watch-scoped official-identity drift guard — the wrist-side counterpart of
/// ConduckTests/OfficialIdentityLockTests, pinning the persistent identifiers
/// no iOS-hosted test can reach. Skips under a non-official (community) build
/// identity, same as the iOS lock suite.
final class OfficialIdentityWatchLockTests: XCTestCase {
    private static let officialNamespace = "ai.gigaduck.agentrelay"

    private func skipUnlessOfficial() throws {
        try XCTSkipUnless(Constants.identityNamespace == Self.officialNamespace,
                          "Official-identity lock — not applicable under a non-official (community) build identity")
    }

    /// Background-URLSession identifiers must never change across app updates —
    /// in-flight wrist uploads from the previous version would orphan.
    func testWatchSTTSessionIdentifierIsFrozen() throws {
        try skipUnlessOfficial()
        XCTAssertEqual(WatchAudioUploader.sessionIdentifier, "ai.gigaduck.agentrelay.watch.stt")
    }

    /// The control-widget kind lives in the WIDGET appex (not a valid test
    /// host), so read the built artifact embedded in this test's host app.
    /// The CamelCase bundle-id base is load-bearing: a lowercase namespace
    /// derivation would silently orphan every user-placed control.
    func testWidgetControlKindIsFrozenInEmbeddedAppex() throws {
        try skipUnlessOfficial()
        let plugins = try XCTUnwrap(Bundle.main.builtInPlugInsURL,
                                    "Test host has no PlugIns directory — expected the watch app with its embedded widget appex")
        let appex = try XCTUnwrap(Bundle(url: plugins.appendingPathComponent("ConduckWatchExtension.appex")),
                                  "Widget appex missing from the watch app test host")
        XCTAssertEqual(appex.object(forInfoDictionaryKey: "ConduckControlKind") as? String,
                       "ai.gigaduck.AgentRelay.watch.RecordNoteControl")
    }
}

// MARK: - Ask destination rows

final class WatchAskDestinationRowsTests: XCTestCase {

    @MainActor
    func testColdCoordinatorSessionWaitsForActivationOnce() async throws {
        var activated = false
        var activationCalls = 0
        var pauses = 0
        try await CoordinatorConsultation.awaitSessionActivation(
            isActivated: { activated },
            activate: { activationCalls += 1 },
            pause: {
                pauses += 1
                if pauses == 2 { activated = true }
            },
            maximumAttempts: 3
        )
        XCTAssertEqual(activationCalls, 1)
        XCTAssertEqual(pauses, 2)
    }

    @MainActor
    func testActivationTimeoutRefusesTheCoordinatorRequest() async {
        do {
            try await CoordinatorConsultation.awaitSessionActivation(
                isActivated: { false }, activate: {}, pause: {}, maximumAttempts: 2
            )
            XCTFail("An inactive session cannot carry a routing request.")
        } catch CoordinatorVoiceProblem.connection {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testCoordinatorIsAnExplicitChoiceBeforeDirectGateways() {
        XCTAssertEqual(
            WatchAskDestinationRows.rows(configured: ["hermes", "openclaw"], coordinator: true),
            [.coordinator, .gateway("hermes"), .gateway("openclaw")]
        )
        XCTAssertTrue(WatchAskDestinationRows.rows(configured: [], coordinator: true).isEmpty)
        XCTAssertNotEqual(WatchRoute.coordinator, WatchRoute.thread(ConversationRecord.coordinatorHomeID))
    }

    @MainActor
    func testCoordinatorOfferIsAWatchLocalDisplayHintWithoutCredentialsOrPermission() {
        let stores = SettingsDependencies.inMemory()
        let reader = WatchSettingsReader(dependencies: stores)
        XCTAssertFalse(reader.offersCoordinator)
        reader.updateFromContext([CoordinatorVoiceWire.watchAvailabilityFlag: true])
        reader.updateFromContext([Constants.watchEnabledKey: false])
        XCTAssertFalse(reader.isWatchEnabled())
        XCTAssertTrue(reader.offersCoordinator)
        XCTAssertTrue(reader.configuredBackendRefs().isEmpty)
        let restored = WatchSettingsReader(dependencies: stores)
        XCTAssertTrue(restored.offersCoordinator)
        restored.updateFromContext([CoordinatorVoiceWire.watchAvailabilityFlag: false])
        XCTAssertFalse(WatchSettingsReader(dependencies: stores).offersCoordinator)
    }

    @MainActor
    func testOnlyCurrentCoordinatorDeliveryCanOpenMainChatOnce() {
        let result = CoordinatorWatchResult()
        let stale = result.begin()
        let live = result.begin()
        result.sent(to: UUID(), for: stale)
        XCTAssertNil(result.takeDelivery())
        let task = UUID()
        result.sent(to: task, for: live)
        XCTAssertNil(result.card)
        XCTAssertEqual(result.takeDelivery(), task)
        XCTAssertNil(result.takeDelivery())
        result.sent(to: task, for: live)
        XCTAssertNil(result.takeDelivery())
    }

    @MainActor
    func testInterruptedCoordinatorLookupReleasesEditorWithoutClosingNextPromptOrAcceptedSend() {
        let display = CoordinatorWatchResult()
        let interrupted = display.begin()
        display.close(ifCurrent: interrupted)
        XCTAssertNil(display.invocation)
        let current = display.begin()
        let prompt = CoordinatorShortcutCard(.confirm("Office"))
        XCTAssertTrue(display.show(prompt, for: current))
        display.close(ifCurrent: interrupted)
        XCTAssertEqual(display.card?.title, prompt.title)
        let sent = UUID()
        display.sent(to: sent, for: current)
        display.close(ifCurrent: current)
        XCTAssertEqual(display.takeDelivery(), sent)
    }

    /// Roster order is the iPhone's order, neither sorted nor reordered here:
    /// a gateway that silently changes position between presses is a chooser
    /// that trains the wrong muscle memory.
    func testGatewaysKeepRosterOrderWhenCoordinatorIsOff() {
        XCTAssertEqual(
            WatchAskDestinationRows.rows(configured: ["b", "a"]),
            [.gateway("b"), .gateway("a")]
        )
    }
}

// MARK: - Ask destination labels
//
// The chooser is a decision, and a label that cannot be told from the one
// above it is not one. The shared shortener is a head cut at 16 characters —
// right for the error banner and the sentence read aloud in the car, wrong on
// its own for a wrist surface where two gateways are compared side by side —
// so the wrist disambiguates locally and hands VoiceOver the untruncated name.

@MainActor
final class WatchGatewayLabelTests: XCTestCase {

    private func gateway(_ name: String) -> CustomGateway {
        CustomGateway(id: UUID(), name: name)
    }

    /// The failure this exists for: two customs the user named after the same
    /// machine. Under the shared shortener alone both rows read "Frankfurt
    /// produ…" and the chooser is a coin flip.
    func testCollidingCustomNamesGetLabelsThatCanBeToldApart() {
        let alpha = gateway("Frankfurt production alpha")
        let beta = gateway("Frankfurt production beta")
        let customs = [alpha, beta]

        let sharedShortForm = RemoteAgentRefMetadata.shortDisplayName(for: alpha.ref, customs: customs)
        XCTAssertEqual(
            sharedShortForm,
            RemoteAgentRefMetadata.shortDisplayName(for: beta.ref, customs: customs),
            "Control: the shared shortener genuinely collapses these two names — without that, this case proves nothing."
        )

        let alphaLabel = WatchGatewayLabel.visible(for: alpha.ref, customs: customs)
        let betaLabel = WatchGatewayLabel.visible(for: beta.ref, customs: customs)

        XCTAssertNotEqual(alphaLabel, betaLabel,
                          "Two rows that read identically are one row as far as the person tapping is concerned.")
        XCTAssertTrue(alphaLabel.hasSuffix("alpha"), "The label must show the part that differs, not the part they share.")
        XCTAssertTrue(betaLabel.hasSuffix("beta"))
    }

    /// Three names, two of which agree for longer than the group does: each
    /// still opens at a character that tells it from every name it collides
    /// with.
    func testEveryRowOfALongerCollidingGroupIsDistinct() {
        let customs = [
            gateway("Frankfurt production alpha one"),
            gateway("Frankfurt production alpha two"),
            gateway("Frankfurt production beta")
        ]
        let labels = customs.map { WatchGatewayLabel.visible(for: $0.ref, customs: customs) }

        XCTAssertEqual(Set(labels).count, customs.count,
                       "Every colliding row needs its own label, not just the first two: \(labels)")
        for label in labels {
            XCTAssertLessThanOrEqual(label.count, RemoteAgentRefMetadata.shortDisplayNameLimit + 1,
                                     "A disambiguated label stays inside the shared budget plus its leading ellipsis: \(label)")
        }
    }

    /// The case a per-name answer gets wrong. Two of these three agree far past
    /// the point the group does, so a label anchored on the name it agrees with
    /// LONGEST throws away the half that carries the difference — and lands on
    /// the third name's label. The group has to be resolved as a set.
    func testTwoNamesThatDivergeLateStillDoNotBorrowAThirdNamesLabel() {
        let customs = [
            gateway("Frankfurt production alpha one"),
            gateway("Frankfurt production alpha two"),
            gateway("Frankfurt production one")
        ]

        let sharedShortForm = RemoteAgentRefMetadata.shortDisplayName(for: customs[0].ref, customs: customs)
        for custom in customs {
            XCTAssertEqual(
                RemoteAgentRefMetadata.shortDisplayName(for: custom.ref, customs: customs),
                sharedShortForm,
                "Control: all three genuinely collapse to one string under the shared shortener."
            )
        }

        let labels = customs.map { WatchGatewayLabel.visible(for: $0.ref, customs: customs) }

        XCTAssertEqual(Set(labels).count, customs.count,
                       "Two gateways reading the same label are one row to the person tapping: \(labels)")
        for label in labels.prefix(2) {
            XCTAssertTrue(
                label.contains("alpha"),
                """
                A label anchored on the name it agrees with LONGEST throws away "alpha", which is \
                the half that tells these two from the third name. Unique is not enough — the \
                label has to carry the difference: \(labels)
                """
            )
        }
        for label in labels {
            XCTAssertLessThanOrEqual(label.count, RemoteAgentRefMetadata.shortDisplayNameLimit + 1,
                                     "A disambiguated label stays inside the shared budget plus its leading ellipsis: \(label)")
        }
    }

    /// The collision a group-only answer cannot see: a gateway whose name is
    /// SHORT enough to be left alone, and which already reads exactly like the
    /// label the colliding pair beside it resolves to. Its short form is not a
    /// truncation, so it never enters that pair's group — and the roster ends up
    /// with two rows saying "…alpha" anyway. Uniqueness has to be checked over
    /// the whole roster, untouched labels included.
    func testAShortNameThatAlreadyReadsLikeADisambiguatedLabelStillGetsItsOwnRow() {
        let customs = [
            gateway("Frankfurt production alpha"),
            gateway("Frankfurt production beta"),
            gateway("…alpha")
        ]

        let sharedShortForm = RemoteAgentRefMetadata.shortDisplayName(for: customs[0].ref, customs: customs)
        XCTAssertEqual(
            RemoteAgentRefMetadata.shortDisplayName(for: customs[1].ref, customs: customs),
            sharedShortForm,
            "Control: the first two genuinely collapse to one string under the shared shortener."
        )
        XCTAssertEqual(
            RemoteAgentRefMetadata.shortDisplayName(for: customs[2].ref, customs: customs),
            customs[2].name,
            "Control: the third name is short enough that the shortener leaves it exactly as typed — which is "
            + "why a group-only pass never looks at it."
        )

        let labels = customs.map { WatchGatewayLabel.visible(for: $0.ref, customs: customs) }

        XCTAssertEqual(Set(labels).count, customs.count,
                       "Three gateways, three rows the person can tell apart: \(labels)")
        for label in labels {
            XCTAssertLessThanOrEqual(label.count, RemoteAgentRefMetadata.shortDisplayNameLimit + 1,
                                     "A disambiguated label stays inside the shared budget plus its leading ellipsis: \(label)")
        }
    }

    /// The residual case the ordinal exists for: nothing in the names can tell
    /// them apart, so the label says WHICH of them this row is rather than
    /// pretending they differ.
    func testIdenticallyNamedGatewaysStillGetOneLabelEach() {
        let customs = [
            gateway("Frankfurt production alpha"),
            gateway("Frankfurt production alpha")
        ]

        let labels = customs.map { WatchGatewayLabel.visible(for: $0.ref, customs: customs) }

        XCTAssertEqual(Set(labels).count, customs.count, "Same name, still two rows: \(labels)")
        for label in labels {
            XCTAssertLessThanOrEqual(label.count, RemoteAgentRefMetadata.shortDisplayNameLimit + 1, label)
        }
    }

    /// The shared policy is untouched for everyone else — this is a local
    /// answer to a local problem, not a new app-wide naming rule.
    func testANameThatCollidesWithNothingKeepsTheSharedShortForm() {
        let customs = [gateway("Frankfurt production alpha"), gateway("Reykjavik box")]
        for custom in customs {
            XCTAssertEqual(
                WatchGatewayLabel.visible(for: custom.ref, customs: customs),
                RemoteAgentRefMetadata.shortDisplayName(for: custom.ref, customs: customs),
                "\(custom.name) shares its short form with nothing, so it must read exactly as it does everywhere else."
            )
        }
        for backend in RemoteAgentBackend.allCases {
            XCTAssertEqual(
                WatchGatewayLabel.visible(for: .builtin(backend), customs: customs),
                RemoteAgentRefMetadata.shortDisplayName(for: .builtin(backend), customs: customs),
                "A built-in's name is compiled in and short; nothing here may reshape it."
            )
        }
    }

    /// A custom with no usable name resolves to its monogram / the generic
    /// label, which is not a truncation of anything — reshaping THAT would
    /// invent a name for a gateway that has none.
    func testAnUnnamedCustomIsLeftOnItsFallbackLabel() {
        let unnamed = CustomGateway(id: UUID(), name: "   ", monogram: "FR")
        let customs = [unnamed, gateway("Frankfurt production alpha")]

        XCTAssertEqual(WatchGatewayLabel.visible(for: unnamed.ref, customs: customs),
                       RemoteAgentRefMetadata.shortDisplayName(for: unnamed.ref, customs: customs))
    }

    /// VoiceOver gets the name whole. A watch face runs out of width; the ear
    /// does not.
    func testTheSpokenLabelIsNeverCut() {
        let long = gateway("Frankfurt production alpha")
        let customs = [long, gateway("Frankfurt production beta")]

        XCTAssertEqual(WatchGatewayLabel.spoken(for: long.ref, customs: customs), long.name)
        XCTAssertGreaterThan(long.name.count, RemoteAgentRefMetadata.shortDisplayNameLimit,
                             "Control: the name must be long enough that the visible label really is cut.")
        XCTAssertNotEqual(WatchGatewayLabel.spoken(for: long.ref, customs: customs),
                          WatchGatewayLabel.visible(for: long.ref, customs: customs))
    }
}
