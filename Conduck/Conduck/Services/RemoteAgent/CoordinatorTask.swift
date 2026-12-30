// SPDX-License-Identifier: Apache-2.0

// A task is one real gateway-bound conversation. The local identity and the
// reviewed last reply stay on the user's devices. Only the bounded opening is
// used to distinguish two jobs assigned to the same gateway in a decision.

import Foundation

nonisolated struct CoordinatorTaskRef: Hashable, Codable, Sendable {
    let conversationID: UUID
    let tailID: UUID
    var seal: String? = nil
}

nonisolated struct CoordinatorTask: Codable, Equatable, Sendable {
    let ref: CoordinatorTaskRef
    let backend: String
    let opening: String
    let active: Bool

    static func excerpt(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(96))
    }
}

nonisolated struct CoordinatorTaskContext: Codable, Equatable, Sendable {
    let tasks: [CoordinatorTask]
    var hasUnresolvedTasks = false
    static let empty = Self(tasks: [])
    static let limit = 4

    var valid: Bool {
        tasks.count <= Self.limit && tasks.filter(\.active).count <= 1
            && Set(tasks.map(\.ref.conversationID)).count == tasks.count
            && tasks.allSatisfy {
                !$0.opening.isEmpty && $0.opening.utf8.count <= 512
                    && $0.opening == CoordinatorTask.excerpt($0.opening)
                    && ($0.ref.seal?.utf8.count ?? 0) <= 64
                    && !$0.backend.isEmpty && $0.backend.utf8.count <= 64
            }
    }
}

nonisolated struct CoordinatorRoute: Equatable, Sendable {
    let gatewayIndex: Int
    let task: CoordinatorTaskRef?
    let canSendAutomatically: Bool
}
