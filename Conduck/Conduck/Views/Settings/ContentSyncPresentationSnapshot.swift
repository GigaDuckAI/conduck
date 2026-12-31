// SPDX-License-Identifier: Apache-2.0

// Cache the preference used by conversation deletion prompts. The canonical
// persistence gates still read the preference store directly.

import Foundation

nonisolated final class ContentSyncPresentationSnapshot: @unchecked Sendable {
    static let shared = ContentSyncPresentationSnapshot()

    private let lock = NSLock()
    private let preferences: ContentSyncPreferenceStore
    private let notifications: NotificationCenter
    private var enabled: Bool
    private var observers: [NSObjectProtocol] = []

    init(preferences: ContentSyncPreferenceStore = .shared, notifications: NotificationCenter = .default) {
        self.preferences = preferences
        self.notifications = notifications
        enabled = (try? preferences.readEnabled()) ?? true
        for name in [Notification.Name.contentSyncPreferenceDidChange, .contentSyncStateDidChange] {
            observers.append(notifications.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                // A transient lock refusal is not a saved OFF. Keep the last
                // good value; the runtime's recovery event retries this read.
                guard let self, let next = try? self.preferences.readEnabled() else { return }
                self.lock.lock()
                self.enabled = next
                self.lock.unlock()
            })
        }
    }

    deinit {
        for observer in observers { notifications.removeObserver(observer) }
    }

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }
}
