// SPDX-License-Identifier: Apache-2.0

// Conduck
// GuidedSetupStartTests.swift
//
// Connection-guide entry and pairing targets, plus the default gateway label
// shown in Settings before any gateway is configured.

import XCTest
@testable import Conduck

final class GuidedSetupStartTests: XCTestCase {
    func testAddConnectionStartsAtChooserAndImportsWithoutLockedTarget() {
        let paths: [GatewayPath?] = [nil, .later]
        for path in paths {
            XCTAssertEqual(GuidedGatewaySetupView.initialStep(initialPath: path), .chooser)
            XCTAssertNil(GuidedGatewaySetupView.pairingTarget(initialPath: path))
        }
    }

    func testDeepLinksEnterTheirConnectionStepsWithoutLockedTarget() {
        XCTAssertEqual(GuidedGatewaySetupView.initialStep(initialPath: .selfHosted), .fork)
        XCTAssertEqual(GuidedGatewaySetupView.initialStep(initialPath: .hostedModel), .hostedModel)
        XCTAssertNil(GuidedGatewaySetupView.pairingTarget(initialPath: .selfHosted))
        XCTAssertNil(GuidedGatewaySetupView.pairingTarget(initialPath: .hostedModel))
    }

    func testUnconfiguredCustomQuickConnectStartsAtForkAndLocksTarget() {
        let target = RemoteAgentRef.custom(UUID())
        let path = GatewayPath.quickConnect(target: target, needsSetup: true)
        XCTAssertEqual(GuidedGatewaySetupView.initialStep(initialPath: path), .fork)
        XCTAssertEqual(GuidedGatewaySetupView.pairingTarget(initialPath: path), target)
    }

    func testConfiguredCustomQuickConnectStartsAtCommandsAndLocksTarget() {
        let target = RemoteAgentRef.custom(UUID())
        let path = GatewayPath.quickConnect(target: target, needsSetup: false)
        XCTAssertEqual(GuidedGatewaySetupView.initialStep(initialPath: path), .commands)
        XCTAssertEqual(GuidedGatewaySetupView.pairingTarget(initialPath: path), target)
    }

    func testSelfHostedPresetQuickConnectStartsAtCommandsAndLocksTarget() {
        for target in [RemoteAgentRef.builtin(.openclaw), .builtin(.hermes)] {
            for needsSetup in [true, false] {
                let path = GatewayPath.quickConnect(target: target, needsSetup: needsSetup)
                XCTAssertEqual(GuidedGatewaySetupView.initialStep(initialPath: path), .commands)
                XCTAssertEqual(GuidedGatewaySetupView.pairingTarget(initialPath: path), target)
            }
        }
    }

    func testHostedQuickConnectOpensHostedStepWithoutLockedTarget() {
        for needsSetup in [true, false] {
            let path = GatewayPath.quickConnect(target: .builtin(.openrouter), needsSetup: needsSetup)
            XCTAssertEqual(GuidedGatewaySetupView.initialStep(initialPath: path), .hostedModel)
            XCTAssertNil(GuidedGatewaySetupView.pairingTarget(initialPath: path))
        }
    }

    // MARK: - Fork gateway name (the deep-linked fork's title)

    /// A named custom target names itself on the fork, so the screen confirms WHICH
    /// gateway is being paired.
    func testForkNamesTheDeepLinkedCustomGateway() {
        let id = UUID()
        XCTAssertEqual(
            GuidedGatewaySetupView.forkGatewayName(
                initialPath: .quickConnect(target: .custom(id), needsSetup: true),
                customs: [CustomGateway(id: id, name: "LiteLLM")]
            ),
            "LiteLLM"
        )
    }

    /// THE regression this resolver exists for. A custom gateway minted by "+ Add
    /// custom gateway" and taken straight into Quick connect has a roster entry whose
    /// `name` is EMPTY — not missing — so any resolver keying off "is the entry
    /// there?" hands back "" and the fork renders the title "Connect ". nil instead,
    /// which falls back to the generic title.
    func testForkFallsBackForUnnamedDraft() {
        let id = UUID()
        for name in ["", "   "] {
            XCTAssertNil(
                GuidedGatewaySetupView.forkGatewayName(
                    initialPath: .quickConnect(target: .custom(id), needsSetup: true),
                    customs: [CustomGateway(id: id, name: name)]
                ),
                "an unnamed draft must not produce a blank title (name: \(name.debugDescription))"
            )
        }
    }

    /// A target with no roster entry at all resolves to nil, NOT to the generic
    /// "Custom gateway" label — "Connect Custom gateway" reads worse than the lane
    /// title it would replace.
    func testForkFallsBackWhenRosterEntryMissing() {
        XCTAssertNil(
            GuidedGatewaySetupView.forkGatewayName(
                initialPath: .quickConnect(target: .custom(UUID()), needsSetup: true),
                customs: []
            )
        )
    }

    /// Only a specific custom entry supplies a name for the fork.
    func testForkNamesNothingForNonCustomEntries() {
        let paths: [GatewayPath?] = [
            nil,
            .later,
            .selfHosted,
            .hostedModel,
            .quickConnect(target: .builtin(.openclaw), needsSetup: true),
            .quickConnect(target: .builtin(.openrouter), needsSetup: false)
        ]
        for path in paths {
            XCTAssertNil(
                GuidedGatewaySetupView.forkGatewayName(
                    initialPath: path,
                    customs: [CustomGateway(id: UUID(), name: "LiteLLM")]
                )
            )
        }
    }
}

@MainActor
final class DefaultSelectorDisplayNameTests: XCTestCase {

    /// The "Default for new chats" selector shows "Not configured" when the
    /// configured set is empty — NOT a phantom builtin default (e.g. "OpenClaw").
    /// The synchronous set + assert can't race the VM's async load task (both are
    /// MainActor-isolated; no `await` yields the actor mid-test).
    func testShowsNotConfiguredWhenNothingConfigured() {
        let vm = SettingsViewModel()
        vm.configuredRemoteAgentRefSet = []

        let notConfigured = String(localized: "settings.personalAI.default.notConfigured", defaultValue: "Not configured")
        XCTAssertEqual(vm.defaultSelectorDisplayName, notConfigured)
    }

    /// With at least one configured gateway the selector shows the default ref's
    /// real display name (i.e. it defers to `defaultRemoteAgentDisplayName`).
    ///
    /// The seeded ref is load-bearing: `.openclaw` is also the VM's initial
    /// `defaultRemoteAgentRef`, so this case is "the default IS configured". The
    /// case where it is not is the test below.
    func testShowsDefaultNameWhenConfigured() {
        let vm = SettingsViewModel()
        vm.configuredRemoteAgentRefSet = [.builtin(.openclaw)]

        XCTAssertEqual(vm.defaultSelectorDisplayName, vm.defaultRemoteAgentDisplayName)
        XCTAssertFalse(vm.defaultSelectorNeedsSetup, "The default is in the configured set here.")
        let notConfigured = String(localized: "settings.personalAI.default.notConfigured", defaultValue: "Not configured")
        XCTAssertNotEqual(vm.defaultSelectorDisplayName, notConfigured)
    }

    /// The state the founder hit: gateways work, the DEFAULT is not one of them.
    /// The row keeps naming it — the user has to know WHICH one to fix — and
    /// reports the state on its own line instead of appending to the name, which
    /// would wrap the iPhone row.
    func testFlagsNeedsSetupWhenTheDefaultIsNotConfigured() {
        let vm = SettingsViewModel()
        vm.configuredRemoteAgentRefSet = [.builtin(.hermes)]   // default is still .openclaw

        XCTAssertTrue(vm.defaultSelectorNeedsSetup,
                      "A default that cannot send must not read as an ordinary selection.")
        XCTAssertEqual(vm.defaultSelectorDisplayName, vm.defaultRemoteAgentDisplayName,
                       "The name still identifies which gateway needs the attention.")
    }

    /// A first-run device is not broken — "Not configured" already says everything
    /// true about it, and flagging setup on the never-chosen fallback pointer would
    /// advertise the phantom default the empty-set guard exists to kill.
    func testNothingConfiguredIsNotFlaggedAsNeedingSetup() {
        let vm = SettingsViewModel()
        vm.configuredRemoteAgentRefSet = []

        XCTAssertFalse(vm.defaultSelectorNeedsSetup)
    }

    /// The Settings ROOT summary reads before this screen is ever opened, and it
    /// assumed the default was inside the configured set — so it named a gateway
    /// that could not send AND subtracted it from the count, hiding a working one
    /// ("OpenClaw +4" on a five-gateway device, or a bare "OpenClaw" on a
    /// one-gateway device).
    func testRootSummaryReportsUnavailableRatherThanNamingADeadDefault() {
        let vm = SettingsViewModel()
        vm.configuredRemoteAgentRefSet = [.builtin(.hermes)]   // default is still .openclaw

        // "Unavailable here", never "needs setup": the storage cannot tell a key
        // still crossing iCloud from a configuration abandoned long ago, and only
        // one of those two is a task the user could act on.
        let defaultUnavailable = String(localized: LocalizedStringResource(
            "settings.root.personalAI.defaultUnavailable",
            defaultValue: "Default unavailable here"
        ))
        XCTAssertEqual(vm.personalAISummaryShort, defaultUnavailable)
        let nothingConfigured = String(localized: "settings.root.personalAI.setupNeeded", defaultValue: "Setup needed")
        XCTAssertNotEqual(vm.personalAISummaryShort, nothingConfigured,
                          "Distinct from the nothing-configured state — four gateways still work here.")
        XCTAssertNotEqual(vm.personalAISummaryShort, vm.defaultRemoteAgentDisplayName,
                          "Naming the dead default here is the lie this guard removes.")
    }
}
