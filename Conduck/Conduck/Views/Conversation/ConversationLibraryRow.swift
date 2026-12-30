// SPDX-License-Identifier: Apache-2.0

// A Coordinator topic belongs to the library, never the gateway store.
// Timelines and real chats have different identities even if UUIDs collide.
// Derive rows once before bucketing by day so a topic spanning several days
// has one disclosure, and a swipe always deletes the individual row it names.

import Foundation

nonisolated enum ConversationLibraryRow: Identifiable {
    enum ID: Hashable {
        case chat(UUID)
        case topic(UUID)
    }

    case chat(ConversationRecord, under: Date?)
    case topic(UUID, latest: ConversationRecord, tasks: [ConversationRecord])

    var id: ID {
        switch self {
        case .chat(let chat, _): .chat(chat.id)
        case .topic(let id, _, _): .topic(id)
        }
    }

    var sectionDate: Date {
        switch self {
        case .chat(let chat, let parentDate): parentDate ?? chat.lastActivityAt
        case .topic(_, let latest, _): latest.lastActivityAt
        }
    }

    var deletableChat: ConversationRecord? {
        guard case .chat(let chat, _) = self else { return nil }
        return chat
    }

    /// The input is already sorted by descending activity. Scanning it a
    /// second time preserves stable ordering relative to ordinary chats.
    static func rows(
        _ chats: [ConversationRecord],
        groupTopics: Bool,
        expanded: Set<UUID>
    ) -> [Self] {
        guard groupTopics else { return chats.map { .chat($0, under: nil) } }
        var members: [UUID: [ConversationRecord]] = [:]
        for chat in chats {
            if let id = chat.coordinatorID { members[id, default: []].append(chat) }
        }
        var rows: [Self] = []
        for chat in chats {
            guard let id = chat.coordinatorID else {
                rows.append(.chat(chat, under: nil))
                continue
            }
            guard let tasks = members.removeValue(forKey: id) else { continue }
            rows.append(.topic(id, latest: chat, tasks: tasks))
            if expanded.contains(id) {
                rows.append(contentsOf: tasks.map { .chat($0, under: chat.lastActivityAt) })
            }
        }
        return rows
    }

    /// Show the child that needs attention. Its preview and delivery status
    /// stay together. The topic stays bold for any unseen answer, including
    /// one in a different task. Never load message bodies for hidden children.
    static func representative(
        latest: ConversationRecord,
        tasks: [ConversationRecord],
        state: (ConversationRecord) -> ConversationRowState
    ) -> (chat: ConversationRecord, unseen: Bool) {
        var chosen = latest
        var priority = -1
        var unseen = false
        for task in tasks {
            let item = state(task)
            unseen = unseen || item.hasUnseenReply
            let rank: Int = switch item.activity {
            case .failed where !item.failureAcknowledged: 3
            case .working: 2
            case .answeredUnseen: 1
            default: 0
            }
            if rank > priority {
                priority = rank
                chosen = task
            }
        }
        return (chosen, unseen)
    }
}
