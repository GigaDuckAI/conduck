// SPDX-License-Identifier: Apache-2.0

// All saved gateways are available as soon as their own setup is complete.
// Exercise upgrades, sync and dispatch against isolated in-memory stores.

import XCTest
import Security
@testable import Conduck

final class ConfiguredGatewayTests: XCTestCase {
    private struct Rig {
        let manager: SettingsManager
        let defaults: InMemoryDefaultsStore
        let kvs: InMemoryUbiquitousStore
        let secrets: InMemorySecretStore
        let secretReads: GatewaySecretReadCounter
    }

    private func makeRig(unreadableSecrets: Bool = false) -> Rig {
        let defaults = InMemoryDefaultsStore()
        let kvs = InMemoryUbiquitousStore()
        let secrets = InMemorySecretStore()
        let secretReads = GatewaySecretReadCounter()
        let readableStore: any SecretStore = unreadableSecrets ? UnreadableSecrets(base: secrets) : secrets
        let secretStore = CountingGatewaySecrets(base: readableStore, counter: secretReads)
        let manager = SettingsManager(dependencies: SettingsDependencies(
            defaults: defaults, ubiquitous: kvs, secrets: secretStore,
            cloudAvailability: StubCloudAvailability(available: true),
            changes: InMemoryKVSChangeSource(store: kvs)
        ))
        return Rig(manager: manager, defaults: defaults, kvs: kvs, secrets: secrets, secretReads: secretReads)
    }

    private func save(
        _ ref: RemoteAgentRef, in rig: Rig,
        url: String = "https://gateway.example.test", token: String? = nil,
        name: String = "Saved server"
    ) async -> SettingsManager.GatewayConfigurationCommitResult {
        // Match the editor's validated input: hosted lanes use the descriptor's
        // fixed endpoint, even on their first save. Comparing an arbitrary test
        // URL against that synthesized endpoint would report a host change the
        // real OpenRouter editor cannot request.
        let resolvedURL: URL
        if case .builtin(let backend) = ref {
            resolvedURL = RemoteAgentBackendRegistry.lookup(id: backend).fixedURL ?? URL(string: url)!
        } else {
            resolvedURL = URL(string: url)!
        }
        return await rig.manager.commitRemoteAgentConfiguration(
            ref: ref, url: resolvedURL,
            authScheme: token == nil ? .none : .bearer, token: token,
            fingerprint: nil, model: ref == .builtin(.openrouter) ? "test/model" : nil,
            customGateway: ref.customID.map { CustomGateway(id: $0, name: name) }
        )
    }

    func testLegacySelectionsCannotHideConfiguredGatewaysOrChangeTheDefault() async throws {
        let rig = makeRig()
        let refs = [RemoteAgentRef.builtin(.openclaw), .builtin(.hermes)]
            + (0..<5).map { _ in RemoteAgentRef.custom(UUID()) }
        for ref in refs {
            let result = await save(ref, in: rig, token: "saved-key")
            XCTAssertEqual(result, .committed(urlChanged: true))
        }
        let hosted = await save(.builtin(.openrouter), in: rig, token: "hosted-key")
        XCTAssertEqual(hosted, .committed(urlChanged: false))
        let target = try XCTUnwrap(refs.last)
        await rig.manager.applyUserChosenDefault(target)
        let thread = UUID().uuidString
        rig.defaults.set(thread, forKey: Constants.remoteAgentActiveConversationIDKey)

        // An older device can still sync a choice that excluded this gateway.
        let key = "remoteAgent.freeGatewaySelection.v1"
        let selection = try JSONEncoder().encode([
            "selectedRefs": refs.prefix(3).map(\.rawString),
            "reviewedRefs": refs.map(\.rawString)
        ])
        rig.defaults.set(selection, forKey: key)
        rig.kvs.set(selection, forKey: key)
        await rig.manager.handleICloudChange(KVSChange(reason: .serverChange, changedKeys: [key]))

        let expected = Set(refs + [.builtin(.openrouter)])
        let picker = await rig.manager.newChatPickerSnapshot()
        XCTAssertEqual(Set(picker.configuredRefs), expected)
        XCTAssertEqual(picker.resolution, .usable(target))
        XCTAssertEqual(rig.defaults.string(forKey: Constants.remoteAgentActiveConversationIDKey), thread)
        let bound = await rig.manager.remoteAgentSnapshot(forConversationBackend: target.rawString)
        XCTAssertEqual(bound?.ref, target)
        XCTAssertEqual(bound?.token, "saved-key")
        let envelope = await rig.manager.currentRemoteAgentMultiEnvelope()
        XCTAssertEqual(Set(envelope?.backends.map(\.backendRef) ?? []), Set(expected.map(\.rawString)))

        let next = await save(.custom(UUID()), in: rig)
        XCTAssertEqual(next, .committed(urlChanged: true))
        XCTAssertEqual(rig.kvs.data(forKey: key), selection, "Do not overwrite a legacy device's preference")
    }

    func testImplicitShareUsesChosenGatewayInLargeRoster() async throws {
        let rig = makeRig()
        let target = RemoteAgentRef.custom(UUID())
        for ref in [target, .builtin(.openclaw), .builtin(.hermes), .custom(UUID()), .builtin(.openrouter)] {
            _ = await save(ref, in: rig, token: "fixture")
        }
        await rig.manager.applyUserChosenDefault(target)
        let library = ConversationStore(inMemory: true)
        let result = try await SharedInboxRouting.resolveOrMint(settings: rig.manager, store: library)
        XCTAssertEqual(result.ref, target)
        let threads = try await library.fetchConversations()
        XCTAssertEqual(threads.map(\.backend), [target.rawString])
    }

    func testMissingBearerTokenStillPreventsDispatchUntilRepaired() async {
        let rig = makeRig()
        let ref: RemoteAgentRef = .builtin(.openclaw)
        _ = await save(ref, in: rig, token: "saved-key")
        try? await rig.manager.clearRemoteAgentToken(for: ref)
        let inventory = await rig.manager.remoteAgentInventory()
        XCTAssertTrue(inventory.incompleteRefs.contains(ref))
        XCTAssertFalse(inventory.configuredRefs.contains(ref))
        let repair = await save(ref, in: rig, token: "repaired-key")
        XCTAssertEqual(repair, .committed(urlChanged: false))
    }

    func testUnreadableKeychainPreservesDefinitionsAndOnlyAllowsExplicitlyKeylessGateways() async {
        let rig = makeRig(unreadableSecrets: true)
        _ = await save(.builtin(.openclaw), in: rig, token: "saved-key")
        _ = await save(.custom(UUID()), in: rig, token: "saved-key")
        _ = await save(.custom(UUID()), in: rig, token: "saved-key")
        let inventory = await rig.manager.remoteAgentInventory()
        XCTAssertEqual(inventory.incompleteRefs.count, 3)
        XCTAssertTrue(inventory.configuredRefs.isEmpty)
        let saved = await save(.builtin(.hermes), in: rig)
        XCTAssertEqual(saved, .committed(urlChanged: true))
        let ready = await rig.manager.configuredRemoteAgentRefs()
        XCTAssertEqual(ready, [.builtin(.hermes)])
    }

    func testCredentialFailureLeavesExistingDefinitionUnchangedAndNoPartialNewDefinition() async {
        let rig = makeRig()
        let ref: RemoteAgentRef = .custom(UUID())
        rig.secrets.failWrites(for: Constants.remoteAgentTokenKeychainAccount(for: ref))
        let failed = await save(ref, in: rig, token: "cannot-save")
        XCTAssertEqual(failed, .credentialWriteFailed)
        let empty = await rig.manager.remoteAgentInventory()
        XCTAssertTrue(empty.configuredRefs.isEmpty)
        XCTAssertTrue(empty.customGateways.isEmpty)
        rig.secrets.failWrites(for: nil)
        _ = await save(ref, in: rig, token: "old-token", name: "Original")
        _ = await save(.builtin(.openclaw), in: rig)
        _ = await save(.builtin(.hermes), in: rig)
        rig.secrets.failWrites(for: Constants.remoteAgentTokenKeychainAccount(for: ref))
        let edit = await save(ref, in: rig, url: "https://changed.example.test", token: "new-token", name: "Changed")
        XCTAssertEqual(edit, .credentialWriteFailed)
        let url = await rig.manager.getRemoteAgentURL(for: ref)
        let token = await rig.manager.getRemoteAgentToken(for: ref)
        let row = await rig.manager.customGateway(id: ref.customID!)
        XCTAssertEqual(url?.absoluteString, "https://gateway.example.test")
        XCTAssertEqual(token, "old-token")
        XCTAssertEqual(row?.name, "Original")
    }

    func testConcurrentWindowsPreserveBothAdditionsToAMixedRoster() async {
        let rig = makeRig()
        _ = await save(.builtin(.openclaw), in: rig)
        _ = await save(.builtin(.hermes), in: rig)
        let refs = [RemoteAgentRef.custom(UUID()), .custom(UUID())]
        let results = await withTaskGroup(of: SettingsManager.GatewayConfigurationCommitResult.self) { group in
            for ref in refs {
                group.addTask {
                    await rig.manager.commitRemoteAgentConfiguration(
                        ref: ref, url: URL(string: "https://gateway.example.test")!,
                        authScheme: .none, token: nil, fingerprint: nil, model: nil,
                        customGateway: CustomGateway(id: ref.customID!, name: "Contender")
                    )
                }
            }
            var all: [SettingsManager.GatewayConfigurationCommitResult] = []
            for await result in group { all.append(result) }
            return all
        }
        XCTAssertEqual(results, Array(repeating: .committed(urlChanged: true), count: refs.count))
        let configured = await rig.manager.configuredRemoteAgentRefs()
        XCTAssertEqual(Set(configured), Set(refs + [.builtin(.openclaw), .builtin(.hermes)]))
    }

    func testRestoredRosterRemainsReadableRepairableAndOpenToNewDefinitions() async throws {
        let rig = makeRig()
        let rows = (0..<5).map { CustomGateway(id: UUID(), name: "Synced \($0)") }
        let roster = try JSONEncoder().encode(rows)
        rig.kvs.set(roster, forKey: Constants.customGatewaysRegistryKey)
        await rig.manager.handleICloudChange(KVSChange(
            reason: .serverChange, changedKeys: [Constants.customGatewaysRegistryKey]
        ))
        let restored = await rig.manager.remoteAgentInventory()
        XCTAssertEqual(restored.customGateways.map(\.id), rows.map(\.id))
        XCTAssertEqual(restored.incompleteRefs.count, rows.count)
        let repair = await save(.custom(rows[0].id), in: rig, name: "Repaired")
        XCTAssertEqual(repair, .committed(urlChanged: true))
        let added = await save(.builtin(.openclaw), in: rig)
        XCTAssertEqual(added, .committed(urlChanged: true))
        let hosted = await save(.builtin(.openrouter), in: rig, token: "hosted-key")
        XCTAssertEqual(hosted, .committed(urlChanged: false))
        let final = await rig.manager.customGateways()
        XCTAssertEqual(final.map(\.id), rows.map(\.id))
    }

    func testLateBadgeEditCannotResurrectForgottenGateway() async {
        let rig = makeRig()
        let oldID = UUID()
        _ = await save(.custom(oldID), in: rig)
        _ = await save(.builtin(.openclaw), in: rig)
        _ = await save(.builtin(.hermes), in: rig)
        await rig.manager.deleteCustomGateway(id: oldID)
        let replacementID = UUID()
        _ = await save(.custom(replacementID), in: rig)
        let updated = await rig.manager.updateExistingCustomGatewayBadge(id: oldID, colorID: "teal", monogram: "OLD")
        XCTAssertFalse(updated)
        let roster = await rig.manager.customGateways()
        XCTAssertEqual(roster.map(\.id), [replacementID])
    }

    func testBadgeEditPreservesLatestName() async {
        let rig = makeRig()
        let id = UUID()
        _ = await save(.custom(id), in: rig, name: "Latest name")
        _ = await save(.builtin(.openclaw), in: rig)
        _ = await save(.builtin(.hermes), in: rig)
        let updated = await rig.manager.updateExistingCustomGatewayBadge(id: id, colorID: "teal", monogram: "AI")
        XCTAssertTrue(updated)
        let row = await rig.manager.customGateway(id: id)
        XCTAssertEqual(row?.name, "Latest name")
        XCTAssertEqual(row?.colorID, "teal")
        XCTAssertEqual(row?.monogram, "AI")
    }

    func testMissingDefinitionStillAdoptsTheOnlyConfiguredGateway() async {
        let rig = makeRig()
        _ = await save(.builtin(.hermes), in: rig, token: "readable-token")
        rig.defaults.set(RemoteAgentRef.builtin(.openclaw).rawString, forKey: Constants.remoteAgentDefaultBackendKVSKey)
        let result = await rig.manager.resolveDefaultGateway()
        XCTAssertEqual(result, .adopted(ref: .builtin(.hermes), replacing: .builtin(.openclaw)))
        XCTAssertEqual(rig.defaults.string(forKey: Constants.remoteAgentDefaultBackendKVSKey), RemoteAgentRef.builtin(.hermes).rawString)
    }

    func testLargeRosterUsesLinearSecretReadsForConfiguredProjection() async {
        for count in [8, 32] {
            let rig = makeRig()
            let refs = (0..<count).map { _ in RemoteAgentRef.custom(UUID()) }
            for ref in refs { _ = await save(ref, in: rig, token: "readable-token") }
            rig.secretReads.reset()
            let active = await rig.manager.configuredRemoteAgentRefs()
            XCTAssertEqual(Set(active), Set(refs))
            XCTAssertLessThanOrEqual(rig.secretReads.count, count * 4 + 12,
                "Every retained gateway must not trigger another complete Keychain scan")
        }
    }
}

/// Model a locked Keychain while preserving writes.
private final class UnreadableSecrets: SecretStore, @unchecked Sendable {
    let base: InMemorySecretStore
    init(base: InMemorySecretStore) { self.base = base }
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        (errSecInteractionNotAllowed, nil)
    }
    func add(_ attributes: [String: Any]) -> OSStatus { base.add(attributes) }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        base.update(query, attributes: attributes)
    }
    func delete(_ query: [String: Any]) -> OSStatus { base.delete(query) }
}

/// Counts real calls through the injected storage seam, without a time-based
/// performance threshold or a production-only query hook.
private final class GatewaySecretReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
    func record() { lock.lock(); defer { lock.unlock() }; reads += 1 }
    func reset() { lock.lock(); defer { lock.unlock() }; reads = 0 }
}

private final class CountingGatewaySecrets: SecretStore, @unchecked Sendable {
    let base: any SecretStore
    let counter: GatewaySecretReadCounter
    init(base: any SecretStore, counter: GatewaySecretReadCounter) {
        self.base = base
        self.counter = counter
    }
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        counter.record()
        return base.copyMatching(query)
    }
    func add(_ attributes: [String: Any]) -> OSStatus { base.add(attributes) }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        base.update(query, attributes: attributes)
    }
    func delete(_ query: [String: Any]) -> OSStatus { base.delete(query) }
}
