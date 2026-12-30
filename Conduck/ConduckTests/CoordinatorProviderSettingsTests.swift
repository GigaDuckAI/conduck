// SPDX-License-Identifier: Apache-2.0

// Exercise the device-local router with isolated stores. A routing override
// must never change the answering gateway or borrow another endpoint's key.

import Security
import XCTest
@testable import Conduck

@MainActor
final class CoordinatorProviderSettingsTests: XCTestCase {
    private let hosted = RemoteAgentRef.builtin(.openrouter)
    private let custom = CoordinatorConfiguration(provider: .custom, model: "local/router",
                                                  baseURL: "https://router.example.test/v1")

    private func manager(_ stores: SettingsDependencies = .inMemory(), pro: Bool = true) -> SettingsManager {
        SettingsManager(dependencies: stores, proAccess: { ProAccessSnapshot(hasProAccess: pro) })
    }

    func testSwitchingDecisionModelInvalidatesReviewAndRequiresFreshAutomaticOptIn() async throws {
        let stores = SettingsDependencies.inMemory()
        let settings = manager(stores)
        try await settings.setRemoteAgentToken("fixture-hosted", for: hosted)
        await settings.setRemoteAgentModel("example/answer", for: hosted)
        await settings.setCoordinatorProfile(.init(included: true, capabilities: [.writing]), for: hosted)
        let second = RemoteAgentRef.builtin(.hermes)
        await settings.setRemoteAgentURL(URL(string: "https://agent.example.test"), for: second)
        await settings.setRemoteAgentAuthScheme(.none, for: second)
        await settings.setCoordinatorProfile(.init(included: true, capabilities: [.code]), for: second)
        await settings.setCoordinatorEnabled(true)
        let old = await settings.coordinatorRoster()
        XCTAssertEqual(old.configuration.model, "google/gemini-decision-2")
        XCTAssertNil(old.issue)
        await settings.setCoordinatorAutomatic(true)
        let alternate = CoordinatorConfiguration(model: "example/decision")
        let saved = await settings.saveCoordinatorConfiguration(alternate, customToken: nil, replacing: old)
        XCTAssertTrue(saved)
        await settings.setCoordinatorAutomatic(true, for: old.configuration)
        let changed = await manager(stores).coordinatorRoster()
        XCTAssertFalse(old.stillMatches(changed))
        XCTAssertNil(changed.issue)
        XCTAssertFalse(changed.automatic)
        XCTAssertEqual(changed.configuration, alternate)
        XCTAssertEqual(changed.eligible.first { $0.ref == hosted }?.snapshot.model, "example/answer")
        let stale = await settings.saveCoordinatorConfiguration(.init(), customToken: nil, replacing: old)
        XCTAssertFalse(stale)
        await settings.setCoordinatorAutomatic(true, for: changed.configuration)
        let armed = await settings.coordinatorRoster()
        XCTAssertTrue(armed.automatic)
        let chat = CoordinatorConfiguration(provider: .chat, model: "example/chat")
        let switched = await settings.saveCoordinatorConfiguration(chat, customToken: nil, replacing: armed)
        XCTAssertTrue(switched)
        await settings.setCoordinatorAutomatic(true)
        let review = await settings.coordinatorRoster()
        XCTAssertFalse(review.automatic)
        XCTAssertEqual(review.token, "fixture-hosted")
        XCTAssertEqual(review.configuration, chat)
    }

    func testCustomSecretIsLocalAndCannotCrossAnEndpointOrProviderChange() async throws {
        let cloud = InMemoryUbiquitousStore()
        let secrets = InMemorySecretStore()
        let stores = SettingsDependencies.inMemory(ubiquitous: cloud, secrets: secrets, cloudAvailable: true)
        let settings = manager(stores)
        try await settings.setRemoteAgentToken("fixture-hosted", for: hosted)
        let original = await settings.coordinatorRoster()
        let missing = await settings.saveCoordinatorConfiguration(custom, customToken: nil, replacing: original)
        XCTAssertFalse(missing)
        let saved = await settings.saveCoordinatorConfiguration(custom, customToken: "fixture-local", replacing: original)
        XCTAssertTrue(saved)
        let current = await manager(stores).coordinatorRoster()
        XCTAssertEqual(current.token, "fixture-local")
        XCTAssertEqual(current.configuration, custom)
        let data = try XCTUnwrap(stores.defaults.data(forKey: SettingsManager.coordinatorRoutingPreference))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-local"))
        XCTAssertNil(cloud.object(forKey: SettingsManager.coordinatorRoutingPreference))
        let syncQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: CoordinatorCredentialStore.account,
            kSecAttrSynchronizable as String: true,
            kSecReturnData as String: true
        ]
        XCTAssertEqual(secrets.copyMatching(syncQuery).status, errSecItemNotFound)

        var next = custom
        next.model = "smaller"
        let reused = await settings.saveCoordinatorConfiguration(next, customToken: nil, replacing: current)
        XCTAssertTrue(reused)
        let renamed = await settings.coordinatorRoster()
        XCTAssertEqual(renamed.token, "fixture-local")
        next.baseURL = "https://another.example.test"
        let carried = await settings.saveCoordinatorConfiguration(next, customToken: nil, replacing: renamed)
        XCTAssertFalse(carried)
        secrets.failWrites(for: CoordinatorCredentialStore.account)
        let failed = await settings.saveCoordinatorConfiguration(next, customToken: "fixture-next", replacing: renamed)
        XCTAssertFalse(failed)
        let preserved = await settings.coordinatorRoster()
        XCTAssertEqual(preserved.configuration, renamed.configuration)
        XCTAssertEqual(preserved.token, "fixture-local")
        secrets.failWrites(for: nil)
        let replaced = await settings.saveCoordinatorConfiguration(next, customToken: "fixture-next", replacing: renamed)
        XCTAssertTrue(replaced)
        let other = await settings.coordinatorRoster()
        XCTAssertEqual(other.token, "fixture-next")
        // Simulate an interrupted write restoring the old defaults. The old
        // server must never be given the new credential.
        stores.defaults.set(data, forKey: SettingsManager.coordinatorRoutingPreference)
        let partial = await settings.coordinatorRoster()
        XCTAssertNil(partial.token)
        XCTAssertFalse(partial.hasKey)
        let restored = await settings.saveCoordinatorConfiguration(.init(), customToken: nil, replacing: partial)
        XCTAssertTrue(restored)
        let reset = await settings.coordinatorRoster()
        XCTAssertEqual(reset.token, "fixture-hosted")
        XCTAssertNil(CoordinatorCredentialStore(secrets: secrets).token(for: try XCTUnwrap(next.chatURL)))
    }

    func testKeylessIsExplicitLocalAndSurvivesForgettingOpenRouter() async {
        let stores = SettingsDependencies.inMemory()
        let settings = manager(stores)
        await settings.setCoordinatorEnabled(true)
        let initial = await settings.coordinatorRoster()
        var local = custom
        local.baseURL = "http://192.168.1.10:11434"
        local.auth = .none
        let unpaid = await manager(stores, pro: false).saveCoordinatorConfiguration(
            local, customToken: nil, replacing: initial
        )
        XCTAssertFalse(unpaid)
        let saved = await settings.saveCoordinatorConfiguration(local, customToken: nil, replacing: initial)
        XCTAssertTrue(saved)
        await settings.clearAuxiliaryRemoteAgentSlots(for: hosted)
        await settings.setCoordinatorAutomatic(true)
        let reopened = await manager(stores).coordinatorRoster()
        XCTAssertTrue(reopened.enabled)
        XCTAssertTrue(reopened.hasKey)
        XCTAssertEqual(reopened.token, "")
        XCTAssertFalse(reopened.automatic)
        XCTAssertEqual(reopened.issue, .tooFew)
        local.auth = .bearer
        let rejected = await settings.saveCoordinatorConfiguration(local, customToken: nil, replacing: reopened)
        XCTAssertFalse(rejected)
    }

    func testForgetAfterDowngradeRejectsStaleKeysAndLeavesHostedRoutingOff() async throws {
        let stores = SettingsDependencies.inMemory()
        let settings = manager(stores)
        await settings.setCoordinatorEnabled(true)
        await settings.setCoordinatorAutomatic(true)
        let original = await settings.coordinatorRoster()
        let saved = await settings.saveCoordinatorConfiguration(custom, customToken: "fixture-local", replacing: original)
        XCTAssertTrue(saved)
        let old = await settings.coordinatorRoster()
        let hasHosted = await settings.coordinatorHasHostedKey()
        XCTAssertFalse(hasHosted)
        try await settings.setRemoteAgentToken("fixture-hosted", for: hosted)
        let nowHosted = await settings.coordinatorHasHostedKey()
        XCTAssertTrue(nowHosted)
        let changed = await settings.saveCoordinatorConfiguration(custom, customToken: "fixture-next", replacing: old)
        XCTAssertTrue(changed)
        let free = manager(stores, pro: false)
        let stale = await free.forgetCoordinatorEndpoint(replacing: old)
        XCTAssertFalse(stale)
        let current = await free.coordinatorRoster()
        XCTAssertEqual(current.token, "fixture-next")
        let forgotten = await free.forgetCoordinatorEndpoint(replacing: current)
        XCTAssertTrue(forgotten)
        let restored = await settings.coordinatorRoster()
        XCTAssertFalse(restored.enabled)
        XCTAssertFalse(restored.automatic)
        XCTAssertEqual(restored.configuration, .init())
        XCTAssertEqual(restored.token, "fixture-hosted")
        XCTAssertNil(CoordinatorCredentialStore(secrets: stores.secrets).token(for: try XCTUnwrap(custom.chatURL)))
        XCTAssertNil(stores.defaults.object(forKey: SettingsManager.coordinatorRoutingPreference))
    }

    func testUnreadablePreferencesNeverFallBackToHostedCredentials() async throws {
        let stores = SettingsDependencies.inMemory()
        let settings = manager(stores)
        try await settings.setRemoteAgentToken("fixture-hosted", for: hosted)
        await settings.setCoordinatorEnabled(true)
        await settings.setCoordinatorAutomatic(true)
        stores.defaults.set(Data("corrupt".utf8), forKey: SettingsManager.coordinatorRoutingPreference)
        let broken = await settings.coordinatorRoster()
        XCTAssertNil(broken.token)
        XCTAssertFalse(broken.automatic)
        XCTAssertEqual(broken.issue, .noKey)
    }

    func testPrivateAddressAndProxyPrefixResolveWithoutDuplicateSuffixOrURLSecrets() {
        let base = "https://example.test:3443/api"
        for suffix in ["", "/", "/v1", "/v1/", "/v1/chat/completions", "/v1/chat/completions/"] {
            var input = custom
            input.baseURL = base + suffix
            XCTAssertEqual(input.chatURL?.absoluteString, base + "/v1/chat/completions")
        }
        for invalid in ["http://public.example.test", "https://user@host.test", "https://host.test?secret",
                        "https://host.test#fragment", "https:///v1", "https://host.test:99999"] {
            var input = custom
            input.baseURL = invalid
            XCTAssertNil(input.chatURL)
            XCTAssertFalse(input.isValid)
        }
        XCTAssertFalse(CoordinatorConfiguration(provider: .chat, model: " ").isValid)
        XCTAssertFalse(CoordinatorConfiguration(provider: .decisions, auth: .none).isValid)
        XCTAssertFalse(CoordinatorConfiguration(provider: .chat, baseURL: base).isValid)
    }
}
