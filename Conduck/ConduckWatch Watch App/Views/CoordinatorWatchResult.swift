// SPDX-License-Identifier: Apache-2.0

// A foreground Watch shortcut may finish with no system snippet visible.
// Keep the result readable on the wrist, including when a voice is disabled
// or unavailable. Dismissing this sheet never cancels or sends a draft.

import SwiftUI

@MainActor @Observable
final class CoordinatorWatchResult {
    static let shared = CoordinatorWatchResult()
    private(set) var card: CoordinatorShortcutCard?
    private var expiry: Task<Void, Never>?
    private(set) var invocation: UUID?
    private(set) var sentConversationID: UUID?

    func begin() -> UUID {
        close()
        let id = UUID()
        invocation = id
        // The channel may be interrupted before it even produces a card.
        // Never leave an invisible presentation owning the foreground editor.
        expire(id)
        return id
    }

    /// Cancellation is allowed to retire only its own pending question.
    /// A later press or an accepted delivery owns its own navigation.
    func close(ifCurrent id: UUID) {
        guard invocation == id, sentConversationID == nil else { return }
        close()
    }

    /// The previous voice completion can arrive after a new press, a
    /// dismissal or an ordinary recording. It cannot restore that sheet.
    @discardableResult
    func show(_ card: CoordinatorShortcutCard, for id: UUID) -> Bool {
        guard invocation == id else { return false }
        self.card = card
        expire(id)
        return true
    }

    /// Once the send is accepted, show its task in the Main chat. Keep a
    /// one-shot here so a cold launch can finish mounting its navigation stack.
    func sent(to conversationID: UUID, for id: UUID) {
        guard invocation == id else { return }
        card = nil
        sentConversationID = conversationID
        expire(id)
    }

    func takeDelivery() -> UUID? {
        guard let sentConversationID else { return nil }
        close()
        return sentConversationID
    }

    private func expire(_ id: UUID) {
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard self?.invocation == id else { return }
            self?.close()
        }
    }

    func close() {
        invocation = nil
        expiry?.cancel()
        expiry = nil
        card = nil
        sentConversationID = nil
    }
}

struct CoordinatorWatchResultHost: ViewModifier {
    private let result = CoordinatorWatchResult.shared

    func body(content: Content) -> some View {
        let generation = result.invocation
        content.sheet(isPresented: Binding(get: { result.card != nil }, set: {
            if !$0, result.card != nil, let generation { result.close(ifCurrent: generation) }
        })) {
            if let card = result.card {
                ScrollView {
                    CoordinatorShortcutSnippet(card: card)
                }
                .id(card.text)
            }
        }
        .onChange(of: WatchRecordingCoordinator.shared.pendingStart) { _, started in
            if started { result.close() }
        }
    }
}
