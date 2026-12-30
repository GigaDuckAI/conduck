// SPDX-License-Identifier: Apache-2.0

// Coordinator owns the choice until the draft becomes a durable user turn.
// The ordinary chat pipeline then owns exactly one request and one reply.
// A task is a real conversation on its original gateway. Its siblings in the
// Coordinator timeline are never assembled as request history.

import Foundation
import os

@MainActor
enum CoordinatorDispatch {
    // A second host can be looking at the same topic while the first awaits
    // local acceptance. The stored user turn takes over from this short claim.
    private static var preparing = Set<UUID>()

    /// Direct child sends and manual retries use the original physical
    /// destination too. No routing consultation or Pro entitlement is needed
    /// to use a task as an ordinary direct conversation.
    static func directCheck(
        for row: ConversationRecord, to snapshot: SettingsManager.RemoteAgentSnapshot,
        settings: SettingsManager = .shared, store: ConversationStore = .shared
    ) -> (@Sendable () async -> Bool)? {
        guard let group = row.coordinatorID else { return nil }
        return {
            guard !Task.isCancelled,
                  let latest = try? await store.fetchConversation(id: row.id),
                  latest.coordinatorID == group, CoordinatorTasks.permits(latest, snapshot: snapshot),
                  let current = await settings.remoteAgentSnapshot(forConversationBackend: latest.backend)
            else { return false }
            return !Task.isCancelled && snapshot.hasSameDispatchDestination(as: current)
        }
    }

    static func submit(
        text: String, in group: UUID, task: CoordinatorTaskRef?,
        to recipient: CoordinatorCandidate, roster: CoordinatorRoster,
        resolver: WorkDeskConversationResolver = .init(),
        isCurrent: @escaping @MainActor @Sendable () -> Bool,
        onStart: @escaping @MainActor (ConversationDetailViewModel) -> Void
    ) async -> Bool {
        await withTarget(text: text, in: group, task: task, to: recipient, roster: roster,
                         isCurrent: isCurrent) { review in
            #if os(macOS)
            // Share the actual window registry owner. Opening the child while
            // its reply streams must see the same cancellation handle.
            let owner = UUID()
            guard let retain = resolver.retain else { return false }
            defer { resolver.release(owner) }
            guard let vm = retain(review.conversationID, owner),
                  vm.conversationID == review.conversationID else { return false }
            #else
            let vm = ConversationDetailViewModel(conversationID: review.conversationID)
            #endif
            onStart(vm)
            return await vm.submitUserTurnAwaitingLocalAcceptance(
                text, modality: .text, attachments: [], expectedRef: recipient.ref,
                expectedFileLaneID: nil, expectedGatewaySnapshot: recipient.snapshot,
                coordinatorReview: review
            )
        }
    }

    /// Ephemeral. Neither the roster nor the closure capturing the visible
    /// draft belongs in the conversation, defaults or upload metadata.
    struct Review: Sendable {
        let conversationID: UUID
        fileprivate let seal: String
        fileprivate let group: UUID
        fileprivate let task: CoordinatorTaskRef?
        fileprivate let text: String
        fileprivate let recipient: CoordinatorCandidate
        fileprivate let roster: CoordinatorRoster
        fileprivate let settings: SettingsManager
        fileprivate let store: ConversationStore
        fileprivate let ownsDraft: @MainActor @Sendable () -> Bool

        var appendGuard: ConversationStore.CoordinatorGuard {
            .init(id: group, backend: recipient.ref.rawString, tailID: task?.tailID, seal: seal)
        }

        @MainActor
        func canAppend(_ draft: String, in id: UUID, to snapshot: SettingsManager.RemoteAgentSnapshot?) async -> Bool {
            guard conversationID == id, draft == text, let snapshot,
                  recipient.snapshot.hasSameDispatchDestination(as: snapshot), ownsDraft(),
                  !Task.isCancelled else { return false }
            if let task {
                guard await CoordinatorTasks.isCurrent(task, in: group, backend: recipient.ref.rawString,
                                                       store: store) else { return false }
            } else {
                guard let row = try? await store.fetchConversation(id: id),
                      row.coordinatorID == group, row.coordinatorSeal == seal,
                      row.projectID == nil, row.backend == recipient.ref.rawString,
                      let messages = try? await store.fetchMessages(for: id, newestLimit: 1),
                      messages.isEmpty else { return false }
            }
            let current = await settings.coordinatorRoster()
            return !Task.isCancelled && ownsDraft() && roster.stillMatches(current)
                && InFlightTurnRegistry.shared.liveSince(id) == nil
        }

        /// A lost history fetch must never turn a follow-up like "do that"
        /// into a standalone instruction. A new task has no prior context.
        func acceptsHistory(_ history: ConverseRequest.AssembledPriorTurns?) -> Bool {
            guard let history else { return false }
            if task == nil { return history.turns.isEmpty }
            return history.turns.count >= 2 && history.turns.last?.role == "assistant"
        }

        /// After acceptance, navigating away or clearing the input is
        /// expected. Only the exact saved turn and the live roster authorize
        /// transport. A second check after the usage write closes that gap.
        @MainActor
        func canDispatch(afterAppending id: UUID) async -> Bool {
            guard !Task.isCancelled,
                  await CoordinatorTasks.isCurrent(task, afterAppending: id, to: conversationID,
                                                   in: group, backend: recipient.ref.rawString,
                                                   store: store) else { return false }
            let current = await settings.coordinatorRoster()
            return !Task.isCancelled && roster.stillMatches(current)
        }
    }

    static func withTarget(
        text: String, in group: UUID, task: CoordinatorTaskRef?,
        to recipient: CoordinatorCandidate, roster: CoordinatorRoster,
        settings: SettingsManager = .shared, store: ConversationStore = .shared,
        isCurrent: @escaping @MainActor @Sendable () -> Bool,
        accept: @MainActor (Review) async -> Bool
    ) async -> Bool {
        guard !Task.isCancelled, isCurrent(), roster.issue == nil,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= CoordinatorClient.maxTextBytes,
              roster.eligible.contains(where: {
                  $0.ref == recipient.ref && $0.name == recipient.name && $0.profile == recipient.profile
                      && $0.snapshot.hasSameDispatchDestination(as: recipient.snapshot)
              }), preparing.insert(group).inserted else { return false }
        defer { preparing.remove(group) }
        let fresh = await settings.coordinatorRoster()
        guard roster.stillMatches(fresh), isCurrent(), !Task.isCancelled else { return false }

        let id = task?.conversationID ?? UUID()
        guard let seal = CoordinatorTasks.seal(id: id, snapshot: recipient.snapshot) else { return false }
        if let task {
            guard task.seal == seal, InFlightTurnRegistry.shared.liveSince(id) == nil,
                  await CoordinatorTasks.isCurrent(task, in: group, backend: recipient.ref.rawString,
                                                   store: store) else { return false }
        } else {
            guard (try? await store.createConversation(id: id, backend: recipient.ref.rawString,
                                                       coordinatorID: group, coordinatorSeal: seal)) != nil
            else { return false }
        }

        // The VM retains the actual send in an independent task so a view
        // teardown cannot interrupt an accepted turn. Forward cancellation
        // only as far as the final check before its optimistic append.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let accepted = await withTaskCancellationHandler {
            guard !Task.isCancelled, isCurrent() else { return false }
            let review = Review(conversationID: id, seal: seal, group: group, task: task, text: text,
                                recipient: recipient, roster: roster, settings: settings, store: store,
                                ownsDraft: { isCurrent() && !cancelled.withLock { $0 } })
            return await accept(review)
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        if !accepted && task == nil {
            try? await store.discardEmptyCoordinatorTask(id: id)
        }
        return accepted
    }
}
