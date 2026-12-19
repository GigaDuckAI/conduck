// SPDX-License-Identifier: Apache-2.0

// A foreground connection cannot survive the process that sent it. Record
// only this device's message and attempt IDs so the next launch can offer
// Retry immediately. Never infer ownership from a synced "sending" row, and
// never replay a request whose delivery to the gateway is uncertain.

import Foundation

@MainActor
final class ForegroundReplyRecovery {
    static let shared: ForegroundReplyRecovery = {
        #if DEBUG && !os(watchOS)
        // Screenshot conversations live in a separate, disposable store.
        // They must not consume the real app's recovery markers.
        if QAMode.isScreenshotMode { return ForegroundReplyRecovery(defaults: InMemoryDefaultsStore()) }
        #endif
        return ForegroundReplyRecovery(defaults: SettingsDependencies.processDefault.defaults)
    }()

    private let defaults: any DefaultsStore
    private let key = "chat.pendingForegroundReplies.v1"
    private var pending: [String: String]
    private var didStartRecovery = false

    init(defaults: any DefaultsStore) {
        self.defaults = defaults
        pending = defaults.object(forKey: key) as? [String: String] ?? [:]
    }

    func begin(messageID: UUID, deliveryAttemptID: UUID) {
        pending[messageID.uuidString] = deliveryAttemptID.uuidString
        defaults.set(pending, forKey: key)
        // Flush before handing the POST to the transport. If a later removal
        // is lost at exit, the store checks the exact attempt again.
        defaults.synchronize()
    }

    func end(messageID: UUID, deliveryAttemptID: UUID) {
        guard pending[messageID.uuidString] == deliveryAttemptID.uuidString else { return }
        pending.removeValue(forKey: messageID.uuidString)
        if pending.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(pending, forKey: key) }
    }

    /// Snapshot synchronously in App.init, before the new process can send.
    /// Keep a marker through database errors or another mid-recovery exit.
    @discardableResult
    func recoverAtLaunch(store: ConversationStore? = nil) -> Task<Void, Never>? {
        guard !didStartRecovery else { return nil }
        didStartRecovery = true
        let previous = pending
        guard !previous.isEmpty else { return nil }
        return Task {
            let store = store ?? ConversationStore.shared
            for (message, attempt) in previous {
                guard pending[message] == attempt,
                      let messageID = UUID(uuidString: message),
                      let deliveryAttemptID = UUID(uuidString: attempt) else { continue }
                do {
                    try await store.recoverForegroundTurn(messageID: messageID, deliveryAttemptID: deliveryAttemptID)
                    end(messageID: messageID, deliveryAttemptID: deliveryAttemptID)
                } catch {
                    continue
                }
            }
        }
    }
}
