// SPDX-License-Identifier: Apache-2.0

// Conduck
// ConversationResolver.swift
//
// The macOS window supplies its actual coordinator-owned conversation model.
// This makes the sender, the opened thread, and Stop share one live owner,
// without relying on SwiftUI's application delegate proxy or a global lookup.
// A missing owner fails closed. Other platforms retain their normal sender.

#if !os(watchOS)
import SwiftUI

nonisolated struct ConversationResolver: Sendable {
    let reportVisible: @MainActor @Sendable (UUID, Bool) -> Void
    let retain: (@MainActor @Sendable (UUID, UUID) -> ConversationDetailViewModel?)?
    let release: @MainActor @Sendable (UUID) -> Void

    init(reportVisible: @escaping @MainActor @Sendable (UUID, Bool) -> Void = { _, _ in },
         retain: (@MainActor @Sendable (UUID, UUID) -> ConversationDetailViewModel?)? = nil,
         release: @escaping @MainActor @Sendable (UUID) -> Void = { _ in }) {
        self.reportVisible = reportVisible
        self.retain = retain
        self.release = release
    }
}

private struct ConversationResolverKey: EnvironmentKey {
    static let defaultValue = ConversationResolver()
}

extension EnvironmentValues {
    var conversationResolver: ConversationResolver {
        get { self[ConversationResolverKey.self] }
        set { self[ConversationResolverKey.self] = newValue }
    }
}
#endif
