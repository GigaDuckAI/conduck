// SPDX-License-Identifier: Apache-2.0

// The paired devices exchange a non-secret content sync preference.
// Preserve the original revision so forwarding a setting never creates a new change.

import Foundation

nonisolated enum ContentSyncWatchWire {
    static func encodedPreference(_ preference: ContentSyncPreference?) -> Data? {
        guard let preference else { return nil }
        return try? JSONEncoder().encode(preference)
    }

    static func preference(in payload: [String: Any]) -> ContentSyncPreference? {
        guard let data = payload[ContentSyncPreferenceStore.watchMessageKey] as? Data,
              data.count <= 4_096 else { return nil }
        return ContentSyncPreference.decode(data)
    }
}
