// SPDX-License-Identifier: Apache-2.0

// Conduck
// WatchEndpointPolicyTests.swift
//
// The wrist and the phone must give ONE answer about one server. A gateway URL
// reaches this Watch by three routes (a multi-gateway WCSession envelope, a
// legacy single envelope, and cold App-Group hydration), and
// `remoteAgentConfig(for:)` is the dispatch chokepoint all three funnel through
// — so that is where admissibility is enforced, and this is where it is pinned.
//
// It matters that these assertions exist HERE and not only phone-side: the Watch
// used to carry a hand-copied twin of the policy, justified by the rule being
// four lines long. The rule is no longer four lines — it turns on a byte-exact
// address classifier — and a second copy of that cannot stay in agreement by
// care. The Watch now compiles the canonical `EndpointURLPolicy`; these cases
// are what would fail if someone reintroduced a local copy that drifted.
//
// Cold-launch tests use isolated settings and credentials. URL-only cases
// use keyless auth so the tuple resolves on the URL alone.

import XCTest
@testable import ConduckWatch_Watch_App

@MainActor
final class WatchEndpointPolicyTests: XCTestCase {

    private let reader = WatchSettingsReader.shared

    /// Push ONE keyless gateway at `ref` and hand back whether the reader will
    /// route to it. Timestamps advance off the reader's own high-water mark
    /// because it is a process singleton shared by every test in the run.
    private func resolvedConfig(
        url: String,
        certFingerprintHex: String? = nil,
        ref: String = "openclaw"
    ) -> (url: URL, token: String, authScheme: RemoteAgentAuthScheme, cert: String?, model: String?)? {
        let ts = reader.lastRemoteAgentEnvelopeTimestamp + 1000
        let accepted = reader.updateRemoteAgents(multi: RemoteAgentMultiBroadcastEnvelope(
            backends: [
                RemoteAgentBroadcastEnvelope(
                    backendRef: ref,
                    url: URL(string: url)!,
                    name: nil,
                    model: nil,
                    colorID: nil,
                    monogram: nil,
                    token: nil,
                    authScheme: .none,
                    certFingerprintHex: certFingerprintHex,
                    activeSessionID: nil,
                    timestamp: ts
                )
            ],
            defaultBackendRef: ref,
            timestamp: ts,
            sessionPolicy: nil
        ))
        XCTAssertTrue(accepted, "Precondition: a strictly newer envelope must apply.")
        return reader.remoteAgentConfig(for: ref)
    }

    // MARK: - Cold launches

    func testStaleKVSAddressCannotRedirectOrReviveARetainedCredential() {
        let stores = SettingsDependencies.inMemory()
        let ref = RemoteAgentBackend.openclaw.rawValue
        let current = URL(string: "https://current.example.test")!
        let old = "https://previous.example.test"
        stores.ubiquitous.set(old, forKey: Constants.remoteAgentURLKey(for: .openclaw))
        stores.ubiquitous.set(old, forKey: Constants.remoteAgentURLKey)
        XCTAssertTrue(WatchIdentityResolver.storeRemoteAgentToken("fixture", for: ref, secrets: stores.secrets))

        let first = WatchSettingsReader(dependencies: stores)
        XCTAssertNil(first.remoteAgentConfig(for: ref), "KVS alone cannot authorize a destination.")
        XCTAssertNil(first.remoteAgentURL)
        XCTAssertTrue(first.updateRemoteAgent(
            backend: .openclaw, url: current, fingerprint: nil, token: "fixture", sessionID: nil, timestamp: 1
        ))
        let relaunched = WatchSettingsReader(dependencies: stores)
        XCTAssertEqual(relaunched.remoteAgentConfig(for: ref)?.url, current)
        XCTAssertEqual(relaunched.remoteAgentURL, current)

        // The phone omits OpenClaw but keeps Hermes. Only a full teardown
        // deletes built-in tokens, so the stale URL alone could revive it.
        let other = RemoteAgentBroadcastEnvelope(
            backendRef: "hermes", url: URL(string: "https://other.example.test")!,
            name: nil, model: nil, colorID: nil, monogram: nil, token: nil,
            authScheme: .none, certFingerprintHex: nil, activeSessionID: nil, timestamp: 2
        )
        XCTAssertTrue(relaunched.updateRemoteAgents(multi: RemoteAgentMultiBroadcastEnvelope(
            backends: [other], defaultBackendRef: "hermes", timestamp: 2, sessionPolicy: nil
        )))
        let afterRemoval = WatchSettingsReader(dependencies: stores)
        XCTAssertNotNil(WatchIdentityResolver.getRemoteAgentToken(for: ref, secrets: stores.secrets))
        XCTAssertNil(afterRemoval.remoteAgentConfig(for: ref))
        XCTAssertEqual(afterRemoval.remoteAgentURL, other.url)
        XCTAssertEqual(afterRemoval.configuredBackendRefs(), ["hermes"])
    }

    func testColdHostedRouteKeepsSelectedModelAndRejectsAnIncompleteOrMisdirectedSnapshot() {
        let stores = SettingsDependencies.inMemory()
        let ref = RemoteAgentBackend.openrouter.rawValue
        let url = URL(string: Constants.openRouterBaseURLString)!
        let model = "example/selected"
        let hosted = RemoteAgentBroadcastEnvelope(
            backendRef: ref, url: url, name: nil, model: model, colorID: nil, monogram: nil,
            token: "fixture", certFingerprintHex: nil, activeSessionID: nil, timestamp: 1
        )
        let first = WatchSettingsReader(dependencies: stores)
        XCTAssertTrue(first.updateRemoteAgents(multi: RemoteAgentMultiBroadcastEnvelope(
            backends: [hosted], defaultBackendRef: ref, timestamp: 1, sessionPolicy: nil
        )))
        let relaunched = WatchSettingsReader(dependencies: stores)
        XCTAssertEqual(relaunched.remoteAgentConfig(for: ref)?.model, model)

        // Simulate older Watch builds that persisted the URL alone.
        let modelKey = Constants.remoteAgentModelKey(for: .builtin(.openrouter))
        stores.defaults.removeObject(forKey: modelKey)
        XCTAssertNil(WatchSettingsReader(dependencies: stores).remoteAgentConfig(for: ref))
        stores.defaults.set(model, forKey: modelKey)
        stores.defaults.set("https://other.example.test", forKey: Constants.remoteAgentURLKey(for: .openrouter))
        XCTAssertNil(WatchSettingsReader(dependencies: stores).remoteAgentConfig(for: ref))
    }

    func testMissingTokenOnlyReusesTheSameEndpointAndStaleUpdatesCannotReplaceIt() {
        let stores = SettingsDependencies.inMemory()
        let settings = WatchSettingsReader(dependencies: stores)
        let original = URL(string: "https://first.example.test")!
        let replacement = URL(string: "https://second.example.test")!
        func apply(_ url: URL, token: String?, at timestamp: TimeInterval) -> Bool {
            settings.updateRemoteAgent(
                backend: .openclaw, url: url, fingerprint: nil,
                token: token, sessionID: nil, timestamp: timestamp
            )
        }
        XCTAssertTrue(apply(original, token: "first", at: 1))
        XCTAssertTrue(apply(original, token: nil, at: 3))
        XCTAssertFalse(apply(replacement, token: "stale", at: 2))
        XCTAssertEqual(settings.remoteAgentConfig(for: "openclaw")?.token, "first")
        XCTAssertTrue(apply(replacement, token: nil, at: 4))
        XCTAssertNil(settings.remoteAgentConfig(for: "openclaw"))
        XCTAssertNil(WatchSettingsReader(dependencies: stores).remoteAgentConfig(for: "openclaw"))
        XCTAssertEqual(WatchIdentityResolver.getRemoteAgentToken(for: "openclaw", secrets: stores.secrets), "first")
        XCTAssertTrue(apply(replacement, token: "second", at: 5))
        XCTAssertEqual(settings.remoteAgentConfig(for: "openclaw")?.token, "second")
    }

    func testFailedCustomCredentialReplacementDisablesOnlyThatRouteUntilRepaired() {
        let secrets = InMemorySecretStore()
        let stores = SettingsDependencies.inMemory(secrets: secrets)
        let settings = WatchSettingsReader(dependencies: stores)
        let ref = RemoteAgentRef.custom(UUID())
        func apply(_ host: String, token: String?, at timestamp: TimeInterval) {
            let custom = RemoteAgentBroadcastEnvelope(
                backendRef: ref.rawString, url: URL(string: "https://\(host).example.test")!,
                name: "Custom", model: nil, colorID: nil, monogram: nil, token: token,
                certFingerprintHex: nil, activeSessionID: nil, timestamp: timestamp
            )
            let other = RemoteAgentBroadcastEnvelope(
                backendRef: "hermes", url: URL(string: "https://other.example.test")!,
                name: nil, model: nil, colorID: nil, monogram: nil, token: nil,
                authScheme: .none, certFingerprintHex: nil, activeSessionID: nil, timestamp: timestamp
            )
            XCTAssertTrue(settings.updateRemoteAgents(multi: RemoteAgentMultiBroadcastEnvelope(
                backends: [custom, other], defaultBackendRef: ref.rawString,
                timestamp: timestamp, sessionPolicy: nil
            )))
        }
        apply("first", token: "first", at: 1)
        XCTAssertNotNil(settings.remoteAgentConfig(for: ref.rawString))
        secrets.failWrites(for: Constants.remoteAgentTokenKeychainAccount(for: ref))
        apply("second", token: "second", at: 2)
        XCTAssertNil(settings.remoteAgentConfig(for: ref.rawString))
        let cold = WatchSettingsReader(dependencies: stores)
        XCTAssertEqual(cold.configuredBackendRefs(), ["hermes"])
        XCTAssertEqual(WatchIdentityResolver.getRemoteAgentToken(for: ref.rawString, secrets: secrets), "first")
        secrets.failWrites(for: nil)
        apply("second", token: nil, at: 3)
        XCTAssertNil(settings.remoteAgentConfig(for: ref.rawString))
        apply("second", token: "second", at: 4)
        XCTAssertEqual(settings.remoteAgentConfig(for: ref.rawString)?.token, "second")
    }

    // MARK: - The carve-out

    /// Plain http toward an address only the local network can reach is
    /// admissible on the wrist too. If it were not, a self-hoster's LAN gateway
    /// would work on the phone and silently report "not configured" on the watch.
    func testPlainHTTPToALocalHostRoutes() {
        XCTAssertEqual(resolvedConfig(url: "http://192.168.1.10:11434")?.url.absoluteString,
                       "http://192.168.1.10:11434")
        XCTAssertEqual(resolvedConfig(url: "http://mac-mini.local:11434")?.url.absoluteString,
                       "http://mac-mini.local:11434")
        XCTAssertEqual(resolvedConfig(url: "http://[fd00::1]:11434")?.url.absoluteString,
                       "http://[fd00::1]:11434")
    }

    // MARK: - The refusals

    /// A dotted DNS name over plain http is refused — iOS would answer -1022,
    /// and the phone reports the same value as not configured.
    func testPlainHTTPToADottedNameIsRefused() {
        XCTAssertNil(resolvedConfig(url: "http://gateway.myhomelab.test:18789"))
        XCTAssertNil(resolvedConfig(url: "http://192.168.1.50.nip.io:8899"),
                     "A name that resolves INTO the private range is still a name — measured -1022.")
        XCTAssertNil(resolvedConfig(url: "http://100.64.0.1:11434"),
                     "CGNAT is outside the exemption, so a tailnet gateway must be https.")
    }

    /// Userinfo stays absolutely refused on BOTH schemes.
    func testUserinfoIsRefusedOnBothSchemes() {
        XCTAssertNil(resolvedConfig(url: "https://u:p@gw.example.test"))
        XCTAssertNil(resolvedConfig(url: "http://u:p@192.168.1.10"))
    }

    /// A saved fingerprint over a plain-http address can never be compared —
    /// nothing hands over a certificate. The wrist fails CLOSED rather than
    /// connecting with the pin silently dropped, which is the same answer the
    /// phone's `remoteAgentSnapshot` read fence gives.
    func testPinPairedWithPlainHTTPIsRefused() {
        let pin = String(repeating: "ab", count: 32)
        XCTAssertNil(resolvedConfig(url: "http://192.168.1.10:11434", certFingerprintHex: pin))
        // The fence is the PAIR: the same address with no pin routes, and the
        // same pin over https routes.
        XCTAssertNotNil(resolvedConfig(url: "http://192.168.1.10:11434"))
        XCTAssertEqual(resolvedConfig(url: "https://gw.example.test", certFingerprintHex: pin)?.cert, pin)
    }

    /// The ordinary case, so a failure above cannot be read as "the harness
    /// never routes anything".
    func testOrdinaryHTTPSRoutes() {
        XCTAssertEqual(resolvedConfig(url: "https://gw.example.test:18789")?.url.absoluteString,
                       "https://gw.example.test:18789")
    }
}
