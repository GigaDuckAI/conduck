// SPDX-License-Identifier: Apache-2.0

// Coordinator preferences stay local to the device and roles stay with the
// reviewed connection. Exercise the same actor APIs as Settings and Chat with
// independent stores, including cross-device edits and key unavailability.

import XCTest
@testable import Conduck

final class CoordinatorSettingsTests: XCTestCase {
    private let agent = RemoteAgentRef.builtin(.hermes)
    private let hosted = RemoteAgentRef.builtin(.openrouter)
    private let address = URL(string: "https://agent.example.test")!
    private let profile = CoordinatorProfile(included: true, capabilities: [.code], notes: "Build logs")

    private func makeManager(_ dependencies: SettingsDependencies = .inMemory(), pro: Bool = true) -> SettingsManager {
        SettingsManager(dependencies: dependencies, proAccess: { ProAccessSnapshot(hasProAccess: pro) })
    }

    #if os(iOS)
    func testSpeakingPromptsDoesNotShareRepliesAndReplyReadingStaysOnThisDevice() async {
        let cloud = InMemoryUbiquitousStore()
        let local = SettingsDependencies.inMemory(ubiquitous: cloud, cloudAvailable: true)
        let settings = makeManager(local)
        await settings.setCoordinatorEnabled(true)
        await settings.setCoordinatorSpeaksPrompts(true)
        let promptsOnly = await settings.coordinatorSpeaksShortReplies()
        XCTAssertFalse(promptsOnly)
        await settings.setCoordinatorSpeaksShortReplies(true)
        await settings.setCoordinatorSpeaksPrompts(false)
        let reopened = makeManager(local)
        let replies = await reopened.coordinatorSpeaksShortReplies()
        let prompts = await reopened.coordinatorSpeaksPrompts()
        XCTAssertTrue(replies)
        XCTAssertFalse(prompts)
        XCTAssertNil(cloud.object(forKey: SettingsManager.coordinatorShortRepliesKey))
        let free = await makeManager(local, pro: false).coordinatorSpeaksShortReplies()
        XCTAssertFalse(free)
        await reopened.setCoordinatorEnabled(false)
        await reopened.setCoordinatorEnabled(true)
        let reset = await reopened.coordinatorSpeaksShortReplies()
        XCTAssertFalse(reset)
    }
    #endif

    @MainActor
    func testModeChangeInvalidatesPreviousRouteWithoutRedirectingOrdinaryCapture() async throws {
        let cloud = InMemoryUbiquitousStore()
        let local = SettingsDependencies.inMemory(ubiquitous: cloud, cloudAvailable: true)
        let settings = makeManager(local)
        await settings.setRemoteAgentURL(address, for: agent)
        await settings.setRemoteAgentAuthScheme(.none, for: agent)
        await settings.setCoordinatorProfile(profile, for: agent)
        try await settings.setRemoteAgentToken("example-hosted", for: hosted)
        await settings.setRemoteAgentModel("example/model", for: hosted)
        await settings.setCoordinatorProfile(CoordinatorProfile(included: true, capabilities: [.writing]), for: hosted)
        await settings.applyUserChosenDefault(agent)
        let captureID = UUID()
        await settings.recordActiveConversation(captureID)
        await settings.setCoordinatorEnabled(true)
        let review = await settings.coordinatorRoster()
        XCTAssertNil(review.issue)
        XCTAssertFalse(review.automatic)

        await settings.setCoordinatorStartsHere(true)
        let beforeSwitch = await settings.coordinatorRoster()
        XCTAssertTrue(review.stillMatches(beforeSwitch))
        await settings.setCoordinatorAutomatic(true)
        let reopened = makeManager(local)
        let automatic = await reopened.coordinatorRoster()
        let opensMain = await reopened.coordinatorStartsHere()
        XCTAssertTrue(automatic.automatic)
        XCTAssertTrue(opensMain)
        XCTAssertFalse(review.stillMatches(automatic))
        XCTAssertNil(cloud.object(forKey: SettingsManager.coordinatorAutomaticKey))
        XCTAssertNil(cloud.object(forKey: SettingsManager.coordinatorStartsHereKey))

        await reopened.setCoordinatorAutomatic(false)
        let backToReview = await reopened.coordinatorRoster()
        XCTAssertFalse(automatic.stillMatches(backToReview))
        XCTAssertTrue(review.stillMatches(backToReview))
        let direct = await reopened.defaultRemoteAgentRef()
        let active = await reopened.currentActiveConversationID()
        XCTAssertEqual(direct, agent)
        XCTAssertEqual(active, captureID)
    }

    func testSingleDraftConsentAndDisabledOrFreeSettingsCannotArmAutomaticDelivery() async {
        let local = SettingsDependencies.inMemory()
        local.defaults.set(true, forKey: "coordinator.enabled")
        local.defaults.set(true, forKey: "coordinator.speakPrompts")
        let settings = makeManager(local)
        await settings.setCoordinatorAutomatic(true)
        await settings.setCoordinatorStartsHere(true)
        let upgraded = await settings.coordinatorRoster()
        XCTAssertFalse(upgraded.enabled)

        await settings.setCoordinatorEnabled(true)
        let free = makeManager(local, pro: false)
        await free.setCoordinatorAutomatic(true)
        await free.setCoordinatorStartsHere(true)
        let initial = await settings.coordinatorRoster()
        let starts = await settings.coordinatorStartsHere()
        let speaks = await settings.coordinatorSpeaksPrompts()
        XCTAssertFalse(initial.automatic)
        XCTAssertFalse(starts)
        XCTAssertFalse(speaks)

        await settings.setCoordinatorAutomatic(true)
        await settings.setCoordinatorStartsHere(true)
        await settings.setCoordinatorSpeaksPrompts(true)
        await free.setCoordinatorEnabled(false)
        await settings.setCoordinatorEnabled(true)
        let reenabled = await settings.coordinatorRoster()
        let opensMain = await settings.coordinatorStartsHere()
        let speaksPrompts = await settings.coordinatorSpeaksPrompts()
        XCTAssertTrue(reenabled.enabled)
        XCTAssertFalse(reenabled.automatic)
        XCTAssertFalse(opensMain)
        XCTAssertFalse(speaksPrompts)
    }

    func testLocalPreferenceAndProfileSurviveRelaunchButNeverGoToCloud() async throws {
        let cloud = InMemoryUbiquitousStore()
        let local = SettingsDependencies.inMemory(ubiquitous: cloud, cloudAvailable: true)
        let settings = makeManager(local)
        await settings.setRemoteAgentURL(address, for: agent)
        try await settings.setRemoteAgentToken("test-account-one", for: agent)
        await settings.setCoordinatorProfile(profile, for: agent)
        await settings.setCoordinatorEnabled(true)
        let restored = await makeManager(local).coordinatorRoster()
        XCTAssertTrue(restored.enabled)
        XCTAssertEqual(restored.candidates.map(\.profile), [profile])

        let key = SettingsManager.coordinatorProfilePrefix + agent.storageKeySuffix
        let data = try XCTUnwrap(local.defaults.data(forKey: key))
        let encoded = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(encoded.contains("test-account-one"))
        XCTAssertFalse(encoded.contains("agent.example.test"))
        XCTAssertNil(cloud.object(forKey: key))
        XCTAssertNil(cloud.object(forKey: SettingsManager.coordinatorEnabledKey))

        let other = makeManager(.inMemory(ubiquitous: cloud, cloudAvailable: true))
        try await other.setRemoteAgentToken("test-account-one", for: agent)
        let peer = await other.coordinatorRoster()
        XCTAssertFalse(peer.enabled)
        XCTAssertEqual(peer.candidates.map(\.profile), [CoordinatorProfile()])
    }

    func testOnlyVerifiedProEnablesRoutingAndAnInactiveGatewayCannotParticipate() async {
        let local = SettingsDependencies.inMemory()
        let settings = makeManager(local, pro: false)
        await settings.setRemoteAgentURL(address, for: agent)
        await settings.setRemoteAgentAuthScheme(.none, for: agent)
        await settings.setCoordinatorProfile(profile, for: agent)
        await settings.setCoordinatorEnabled(true)
        let free = await settings.coordinatorRoster()
        XCTAssertFalse(free.enabled)
        XCTAssertFalse(free.hasPro)
        XCTAssertEqual(free.candidates.map(\.profile), [profile])

        let paid = makeManager(local)
        await paid.setCoordinatorEnabled(true)
        for _ in 0..<Constants.maxConfiguredGateways {
            let gateway = CustomGateway(id: UUID(), name: "Team")
            await paid.upsertCustomGateway(gateway)
            await paid.setRemoteAgentURL(address, for: gateway.ref)
            await paid.setRemoteAgentAuthScheme(.none, for: gateway.ref)
        }
        let paidRoster = await paid.coordinatorRoster()
        XCTAssertTrue(paidRoster.hasPro)
        XCTAssertEqual(paidRoster.candidates.count, Constants.maxConfiguredGateways + 1)
        let chosen = await settings.chooseActiveRemoteAgents([agent])
        XCTAssertTrue(chosen)
        let expired = await settings.coordinatorRoster()
        XCTAssertFalse(expired.hasPro)
        XCTAssertEqual(expired.candidates.map(\.ref), [agent])
        await settings.setCoordinatorEnabled(false)
        let disabled = await settings.coordinatorEnabled()
        XCTAssertFalse(disabled)
    }

    func testCoordinatorUsesTheGatewayKeyIndependentlyOfHostedChatAndSpeech() async throws {
        let settings = makeManager()
        try await settings.setAPIKey("speech-only", forPresetID: "openrouter-stt")
        let voiceOnly = await settings.coordinatorRoster()
        XCTAssertNil(voiceOnly.token)
        try await settings.setRemoteAgentToken("test-hosted", for: hosted)
        let providerOnly = await settings.coordinatorRoster()
        XCTAssertTrue(providerOnly.token == "test-hosted")
        XCTAssertTrue(providerOnly.candidates.isEmpty)
        await settings.setRemoteAgentModel("example/model", for: hosted)
        let chatReady = await settings.coordinatorRoster()
        XCTAssertEqual(chatReady.candidates.map(\.ref), [hosted])
        await settings.setRemoteAgentAuthScheme(.none, for: hosted)
        let invalidAuth = await settings.coordinatorRoster()
        XCTAssertTrue(invalidAuth.candidates.isEmpty)
        XCTAssertNil(invalidAuth.token)
        await settings.setCoordinatorEnabled(true)
        await settings.clearAuxiliaryRemoteAgentSlots(for: hosted)
        let enabled = await settings.coordinatorEnabled()
        XCTAssertFalse(enabled)
    }

    func testMissingCredentialHidesWithoutErasingAndChangedAccountNeedsNewProfile() async throws {
        let settings = makeManager()
        await settings.setRemoteAgentURL(address, for: agent)
        try await settings.setRemoteAgentToken("test-account-one", for: agent)
        await settings.setCoordinatorProfile(profile, for: agent)
        try await settings.clearRemoteAgentToken(for: agent)
        let locked = await settings.coordinatorRoster()
        XCTAssertTrue(locked.candidates.isEmpty)
        try await settings.setRemoteAgentToken("test-account-one", for: agent)
        let accessible = await settings.coordinatorProfile(for: agent)
        XCTAssertEqual(accessible, profile)
        try await settings.setRemoteAgentToken("test-account-two", for: agent)
        let changed = await settings.coordinatorProfile(for: agent)
        XCTAssertEqual(changed, CoordinatorProfile())
    }

    func testStaleEditorCannotOverwriteChangesOrApplyToAReplacement() async throws {
        let settings = makeManager()
        await settings.setRemoteAgentURL(address, for: agent)
        await settings.setRemoteAgentAuthScheme(.none, for: agent)
        let roster = await settings.coordinatorRoster()
        let original = try XCTUnwrap(roster.candidates.first)
        let saved = await settings.setCoordinatorProfile(profile, reviewing: original.snapshot,
                                                         replacing: original.profile)
        XCTAssertTrue(saved)
        let stale = await settings.setCoordinatorProfile(CoordinatorProfile(), reviewing: original.snapshot,
                                                         replacing: original.profile)
        XCTAssertFalse(stale)
        let unchanged = await settings.coordinatorProfile(for: agent)
        XCTAssertEqual(unchanged, profile)
        await settings.setRemoteAgentURL(URL(string: "https://another.example.test"), for: agent)
        let repointed = await settings.setCoordinatorProfile(profile, reviewing: original.snapshot)
        XCTAssertFalse(repointed)
        await settings.setRemoteAgentURL(address, for: agent)
        let back = await settings.coordinatorProfile(for: agent)
        XCTAssertEqual(back, CoordinatorProfile())
    }

    func testPeerEndpointChangeAndLocalForgetClearOnlyTheAffectedProfile() async {
        let cloud = InMemoryUbiquitousStore()
        let local = SettingsDependencies.inMemory(ubiquitous: cloud, cloudAvailable: true)
        let settings = makeManager(local)
        let custom = CustomGateway(id: UUID(), name: "Team")
        await settings.upsertCustomGateway(custom)
        for ref in [agent, custom.ref] {
            await settings.setRemoteAgentURL(address, for: ref)
            await settings.setRemoteAgentAuthScheme(.none, for: ref)
            await settings.setCoordinatorProfile(profile, for: ref)
        }
        let key = Constants.remoteAgentURLKey(for: agent)
        cloud.set("https://peer.example.test", forKey: key)
        await settings.handleICloudChange(KVSChange(reason: .serverChange, changedKeys: [key]))
        let changed = await settings.coordinatorProfile(for: agent)
        let untouched = await settings.coordinatorProfile(for: custom.ref)
        XCTAssertEqual(changed, CoordinatorProfile())
        XCTAssertEqual(untouched, profile)
        await settings.deleteCustomGateway(id: custom.id)
        XCTAssertNil(local.defaults.object(forKey: SettingsManager.coordinatorProfilePrefix + custom.ref.storageKeySuffix))
        await settings.setCoordinatorProfile(profile, for: agent)
        await settings.clearAuxiliaryRemoteAgentSlots(for: agent)
        XCTAssertNil(local.defaults.object(forKey: SettingsManager.coordinatorProfilePrefix + agent.storageKeySuffix))
    }
}
