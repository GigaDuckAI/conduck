// SPDX-License-Identifier: Apache-2.0

// The last request a person made determines the focus, never the order in
// which answers arrive. Before continuing, both the app and shortcut check
// the exact conversation and the reply the routing decision was based on.

import Foundation
import CryptoKit

nonisolated enum CoordinatorTasks {
    // A reconfigured gateway may get the same display name, stored ref
    // and role. A task-specific digest prevents such a replacement from
    // receiving history. No credential or reusable account ID is stored.
    static func seal(id: UUID, destination: Data) -> String {
        let domain = Data(("coordinator.task.v1/" + id.uuidString).utf8)
        return Data(SHA256.hash(data: domain + destination)).base64EncodedString()
    }

    #if !os(watchOS)
    static func seal(id: UUID, snapshot: SettingsManager.RemoteAgentSnapshot) -> String? {
        guard let stamp = CoordinatorVoiceOption.stamp(
            ref: snapshot.ref.rawString, url: snapshot.url, token: snapshot.token,
            authScheme: snapshot.authScheme, model: snapshot.model, cert: snapshot.certFingerprintHex
        ) else { return nil }
        return seal(id: id, destination: stamp)
    }
    #endif

    static func context(in group: UUID, store: ConversationStore = .shared,
                        now: Date = Date()) async throws -> CoordinatorTaskContext {
        let recent = try await store.fetchCoordinatorTasks(id: group, limit: CoordinatorTaskContext.limit)
        let tasks = recent.enumerated().compactMap { index, item -> CoordinatorTask? in
            let age = now.timeIntervalSince(item.userCreatedAt)
            let opening = CoordinatorTask.excerpt(item.opening)
            guard let tail = item.tailID, !opening.isEmpty, opening.utf8.count <= 512 else { return nil }
            return CoordinatorTask(
                ref: CoordinatorTaskRef(conversationID: item.conversation.id, tailID: tail,
                                        seal: item.conversation.coordinatorSeal),
                backend: item.conversation.backend, opening: opening,
                active: index == 0 && age >= 0 && age < 1800
            )
        }
        return CoordinatorTaskContext(tasks: tasks, hasUnresolvedTasks: tasks.count != recent.count)
    }

    static func isCurrent(_ task: CoordinatorTaskRef, in group: UUID, backend: String,
                          store: ConversationStore = .shared) async -> Bool {
        await matches(task, userID: nil, conversationID: task.conversationID,
                      group: group, backend: backend, store: store)
    }

    static func isCurrent(_ task: CoordinatorTaskRef?, afterAppending userMessageID: UUID,
                          to conversationID: UUID, in group: UUID, backend: String,
                          store: ConversationStore = .shared) async -> Bool {
        await matches(task, userID: userMessageID, conversationID: conversationID,
                      group: group, backend: backend, store: store)
    }

    private static func matches(_ task: CoordinatorTaskRef?, userID: UUID?, conversationID: UUID,
                                group: UUID, backend: String, store: ConversationStore) async -> Bool {
        guard !Task.isCancelled,
              let owner = try? await store.fetchConversation(id: conversationID),
              owner.projectID == nil, owner.coordinatorSeal != nil, owner.coordinatorID == group, owner.backend == backend,
              var turns = try? await store.fetchMessages(for: conversationID, newestLimit: Constants.contextMaxTurns + (userID == nil ? 0 : 1)),
              !Task.isCancelled else { return false }
        if let userID {
            guard let last = turns.popLast(), last.id == userID, last.role == "user",
                  last.status == "sending" else { return false }
        }
        guard let task else { return userID != nil && turns.isEmpty }
        // An earlier rejected or in-flight command must not be replayed as
        // context. A partial import is never grounds to start over silently.
        return task.seal == owner.coordinatorSeal && task.conversationID == conversationID && turns.last?.id == task.tailID
            && turns.last?.role == "agent" && turns.first?.role == "user"
            && turns.allSatisfy { $0.role == "agent" || ($0.role == "user" && ($0.status == "sent" || $0.status == nil)) }
    }
}
