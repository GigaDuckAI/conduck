// SPDX-License-Identifier: Apache-2.0

// Conduck
// CustomGatewayRegistryTests.swift
//
// Custom gateway registry CRUD, including edits to large restored rosters.
// Per-gateway credentials and dispatch are covered in ConfiguredGatewayTests.
//
// Isolation: the actor is a `static let shared` singleton, so each test wipes
// the registry + default-pointer keys — in BOTH App-Group defaults and iCloud
// KVS, since `persistCustomGateways` dual-writes — in setUp/tearDown (mirrors
// `SettingsManagerRemoteAgentTests`). `await` is hoisted out of `XCTAssert`
// autoclosures (which don't support concurrency).

import XCTest
@testable import Conduck

final class CustomGatewayRegistryTests: XCTestCase {

    private let defaults = TestStores.defaults

    override func setUp() async throws {
        try await super.setUp()
        wipe()
    }

    override func tearDown() async throws {
        wipe()
        try await super.tearDown()
    }

    private func wipe() {
        let kvs = TestStores.kvs
        for key in [
            Constants.customGatewaysRegistryKey,
            Constants.remoteAgentDefaultBackendKVSKey,
        ] {
            defaults.removeObject(forKey: key)
            kvs.removeObject(forKey: key)
        }
    }

    private func gateway(_ name: String, model: String? = nil) -> CustomGateway {
        CustomGateway(id: UUID(), name: name, model: model)
    }

    /// Simulate a roster restored from storage before opening the editor.
    private func seedPersistedRoster(_ list: [CustomGateway]) {
        guard let data = try? JSONEncoder().encode(list) else {
            return XCTFail("roster encode failed")
        }
        defaults.set(data, forKey: Constants.customGatewaysRegistryKey)
    }

    func testEmptyInitially() async {
        let list = await SettingsManager.shared.customGateways()
        XCTAssertTrue(list.isEmpty)
    }

    func testUpsertAddsAndReadsBack() async {
        let g = gateway("Home vLLM", model: "llama3")
        let ok = await SettingsManager.shared.upsertCustomGateway(g)
        XCTAssertTrue(ok)
        let fetched = await SettingsManager.shared.customGateway(id: g.id)
        XCTAssertEqual(fetched?.name, "Home vLLM")
        XCTAssertEqual(fetched?.model, "llama3")
        let count = await SettingsManager.shared.customGateways().count
        XCTAssertEqual(count, 1)
    }

    func testPersistedRosterRoundTripsThroughJSON() async {
        let g = gateway("Persisted", model: "m")
        _ = await SettingsManager.shared.upsertCustomGateway(g)
        // The actor holds no in-memory cache — a second read re-decodes the
        // UserDefaults JSON, proving the roster persists.
        let again = await SettingsManager.shared.customGateways()
        XCTAssertEqual(again.first?.id, g.id)
        XCTAssertEqual(again.first?.model, "m")
    }

    func testUpdateSameIDDoesNotIncreaseCount() async {
        var g = gateway("A")
        _ = await SettingsManager.shared.upsertCustomGateway(g)
        g.name = "A renamed"
        let ok = await SettingsManager.shared.upsertCustomGateway(g)
        XCTAssertTrue(ok)
        let count = await SettingsManager.shared.customGateways().count
        XCTAssertEqual(count, 1)
        let fetched = await SettingsManager.shared.customGateway(id: g.id)
        XCTAssertEqual(fetched?.name, "A renamed")
    }

    func testLargeRestoredRosterRemainsEditableBeyondTheBadgePalette() async {
        let seeded = (0...RemoteAgentBadgePalette.customPalette.count).map { gateway("Synced\($0)") }
        seedPersistedRoster(seeded)

        var first = seeded[0]
        first.model = "updated"
        await SettingsManager.shared.upsertCustomGateway(first)
        let added = gateway("New")
        await SettingsManager.shared.upsertCustomGateway(added)
        let updated = await SettingsManager.shared.customGateways()
        XCTAssertEqual(updated.map(\.id), seeded.map(\.id) + [added.id])
        XCTAssertEqual(updated.first?.model, "updated")

        await SettingsManager.shared.deleteCustomGateway(id: first.id)
        let remaining = await SettingsManager.shared.customGateways()
        XCTAssertEqual(remaining.map(\.id), seeded.dropFirst().map(\.id) + [added.id])
    }
}
