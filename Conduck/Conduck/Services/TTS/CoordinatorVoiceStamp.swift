// SPDX-License-Identifier: Apache-2.0

// The phone authorizes speech for one current voice configuration. A Watch
// can be behind a settings change or have no cloud key after a cold launch.
// Compare the values the normal settings envelope supplies, without adding
// credentials or voice identifiers to Coordinator's advice.

import CryptoKit
import Foundation

@MainActor
enum CoordinatorVoiceStamp {
    static func make(providerID: String, voice: String?, customModel: String?, apiKey: String?) -> Data? {
        let provider = TTSProvider.lookup(id: providerID)
        // An unknown ID normally resolves to Apple. A version-skewed pair
        // cannot prove that the two sides chose the same voice in that case.
        guard provider.id == providerID else { return nil }
        let values: [String?] = [
            "conduck.coordinator.voice-output.v1", providerID,
            provider.effectiveVoice(override: voice),
            provider.effectiveModel(customModel: customModel),
            apiKey
        ]
        guard let data = try? JSONEncoder().encode(values) else { return nil }
        return Data(SHA256.hash(data: data))
    }

    #if os(watchOS)
    static func matches(_ expected: Data, reader supplied: WatchSettingsReader? = nil) -> Bool {
        let reader = supplied ?? .shared
        return reader.isWatchEnabled() && make(
            providerID: reader.activeTTSProviderID, voice: reader.ttsVoice,
            customModel: reader.ttsCustomModel, apiKey: reader.ttsApiKey
        ) == expected
    }

    /// Attempt one ordinary coalesced settings pull. A delayed reply may
    /// refresh future settings but must never trigger this prompt by itself.
    static func prepare(
        _ expected: Data, reader supplied: WatchSettingsReader? = nil,
        pull: @MainActor () async -> Void = {
            _ = await WatchSessionManager.shared.pullSettingsFromPhone(maxWait: 1.5)
        }
    ) async -> Bool {
        let reader = supplied ?? .shared
        guard !Task.isCancelled, expected.count == 32, reader.isWatchEnabled() else { return false }
        if !matches(expected, reader: reader) { await pull() }
        return !Task.isCancelled && matches(expected, reader: reader)
    }
    #else
    static func phone() async -> Data? {
        let snapshot = await SettingsManager.shared.activeTTSSnapshot()
        guard snapshot.keyState != .unreadable else { return nil }
        return make(providerID: snapshot.providerID, voice: snapshot.voice,
                    customModel: snapshot.customModel, apiKey: snapshot.apiKey)
    }
    #endif
}
