// SPDX-License-Identifier: Apache-2.0

// Each window owns its selection and unsent drafts. Group IDs live only on
// real task conversations. Empty topics do not create phantom chats in the
// library, and Main chat can be opened even on a newly set up device.

import Foundation
import Observation

@MainActor @Observable
final class CoordinatorNavigation {
    private let settings: SettingsManager
    private let store: ConversationStore

    init(settings: SettingsManager = .shared, store: ConversationStore = .shared) {
        self.settings = settings
        self.store = store
    }

    private(set) var chat: CoordinatorChat?
    private(set) var available = false
    private(set) var startsHere = false
    private(set) var issue: CoordinatorIssue?
    private(set) var automatic = false
    private(set) var customs: [CustomGateway] = []
    private(set) var names: [String: String] = [:]
    private(set) var topics: [ConversationRecord] = []
    // Retain the suspended owner until an in-progress append settles. A
    // detached string could revive a delivered draft or lose its Reply pin.
    private(set) var drafts: [UUID: CoordinatorChat] = [:]
    @ObservationIgnored private var generation = 0

    var selectedID: UUID? { chat?.id }
    var isOpen: Bool { chat != nil }
    var isLocked: Bool { chat?.locked == true }

    var unfinishedTopics: [UUID] {
        let saved = Set(topics.compactMap(\.coordinatorID))
        return drafts.compactMap { id, owner in
            id != ConversationRecord.coordinatorHomeID && !saved.contains(id) && !owner.draft.isEmpty ? id : nil
        }.sorted { $0.uuidString < $1.uuidString }
    }

    func open(_ id: UUID = ConversationRecord.coordinatorHomeID) {
        guard available, !isLocked, selectedID != id else { return }
        leave()
        chat = drafts.removeValue(forKey: id) ?? CoordinatorChat(id: id, store: store)
        chat?.resume()
    }

    func leave() {
        guard let chat else { return }
        chat.suspend()
        if !chat.draft.isEmpty || chat.replyingTo != nil || chat.replyUnavailable {
            chat.park()
            drafts[chat.id] = chat
        }
        self.chat = nil
    }

    func newChat() {
        guard available, !isLocked else { return }
        open(UUID())
    }

    func refresh() async {
        generation &+= 1
        let expected = generation
        let start = await settings.coordinatorStartsHere()
        if start && !ProSubscriptionStore.shared.hasLoadedAccess {
            await ProSubscriptionStore.shared.awaitInitialAccess(maximumWait: .seconds(2))
        }
        let roster = await settings.coordinatorRoster()
        let aliases = await settings.customGateways()
        guard generation == expected, !Task.isCancelled else { return }
        available = roster.issue == nil
        startsHere = available && start
        issue = roster.issue
        automatic = roster.automatic
        names = Dictionary(roster.eligible.map { ($0.ref.rawString, $0.name) }, uniquingKeysWith: { first, _ in first })
        customs = aliases
        if let review = chat?.review, !review.stillMatches(roster) { chat?.dismissReview() }
        if available || isOpen { await refreshTopics() }
    }

    func refreshTopics() async {
        guard let records = try? await store.fetchCoordinatorConversations(),
              !Task.isCancelled else { return }
        var entries: [UUID: ConversationRecord] = [:]
        var ordered: [UUID] = []
        for record in records {
            guard let group = record.coordinatorID, group != ConversationRecord.coordinatorHomeID,
                  record.titleSnippet != nil else { continue }
            if entries[group] == nil { ordered.append(group) }
            if record.createdAt < (entries[group]?.createdAt ?? .distantFuture) { entries[group] = record }
        }
        let updated = ordered.compactMap { entries[$0] }
        if updated != topics { topics = updated }
    }

}

@MainActor @Observable
final class CoordinatorChat: Identifiable {
    nonisolated struct Row: Identifiable, Equatable, Sendable {
        let conversation: ConversationRecord
        let message: MessageRecord
        var id: UUID { message.id }
    }

    let id: UUID
    let recorder = InAppAudioRecorder(savesChatRetry: false)
    var draft: String {
        didSet {
            if oldValue != draft && review?.busy != true { dismissReview() }
        }
    }
    private(set) var rows: [Row] = []
    private(set) var hasMore = false
    private(set) var loaded = false
    private(set) var loadFailed = false
    private(set) var review: CoordinatorReview?
    private(set) var replyingTo: CoordinatorTask?
    private(set) var sendingVM: ConversationDetailViewModel?
    private(set) var replyUnavailable = false
    var showsChoices = false
    @ObservationIgnored private var pageSize = 80
    @ObservationIgnored private var reloadID = 0
    @ObservationIgnored private var visible = true

    private let store: ConversationStore

    init(id: UUID, draft: String = "", store: ConversationStore = .shared) {
        self.id = id
        self.draft = draft
        self.store = store
    }

    var lockedForSend: Bool { !loaded || loadFailed || review != nil || replyUnavailable }

    var locked: Bool {
        if review?.busy == true || recorder.isActivelyRecording { return true }
        switch recorder.state {
        case .preparingVoice, .processing: return true
        default: return false
        }
    }

    func suspend() {
        visible = false
        review?.invalidate()
        if review?.busy != true { dismissReview() }
        recorder.cancelProcessing()
        if recorder.isActivelyRecording { recorder.cancelRecording() }
    }

    func park() {
        reloadID &+= 1
        rows = []
        loaded = false
        sendingVM = nil
    }

    func resume() { visible = true }

    func reload(more: Bool = false) async {
        reloadID &+= 1
        let generation = reloadID
        if more { pageSize += 80 }
        let limit = pageSize
        do {
            let timeline = try await store.fetchCoordinatorTimeline(id: id, newestLimit: limit + 1)
            guard !Task.isCancelled, generation == reloadID else { return }
            let sorted = Self.merge(timeline)
            hasMore = sorted.count > limit
            let current = Array(sorted.suffix(limit))
            if rows != current { rows = current }
            loadFailed = false
            if let vm = sendingVM, !vm.isAwaitingReply,
               !rows.contains(where: { $0.conversation.id == vm.conversationID && $0.message.status == "sending" }) {
                sendingVM = nil
            }
        } catch {
            guard !Task.isCancelled, generation == reloadID else { return }
            loadFailed = true
        }
        loaded = true
    }

    nonisolated static func merge(_ timeline: ConversationStore.CoordinatorTimeline) -> [Row] {
        var result: [Row] = []
        for conversation in timeline.conversations {
            guard let messages = timeline.messagesByConversation[conversation.id] else { continue }
            for message in messages {
                result.append(Row(conversation: conversation, message: message))
            }
        }
        result.sort { left, right in
            if left.message.createdAt == right.message.createdAt { return left.id.uuidString < right.id.uuidString }
            return left.message.createdAt < right.message.createdAt
        }
        return result
    }

    func reply(to row: Row) {
        guard !locked else { return }
        dismissReview()
        replyingTo = nil
        guard row.conversation.coordinatorID == id, row.conversation.projectID == nil,
              let last = rows.last(where: { $0.conversation.id == row.conversation.id }),
              last.message.role == "agent", let seal = last.conversation.coordinatorSeal else {
            replyUnavailable = true
            return
        }
        replyUnavailable = false
        replyingTo = CoordinatorTask(
            ref: .init(conversationID: last.conversation.id, tailID: last.message.id, seal: seal),
            backend: last.conversation.backend, opening: last.conversation.displayTitle, active: false
        )
    }

    func unpin() {
        guard !locked else { return }
        dismissReview()
        replyingTo = nil
        replyUnavailable = false
    }

    func dismissReview() {
        guard review?.busy != true else { return }
        review?.invalidate()
        review = nil
        showsChoices = false
    }

    func submit(resolver: WorkDeskConversationResolver) async {
        guard visible, !locked, !lockedForSend,
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let pending = CoordinatorReview(draft: draft, group: id)
        review = pending
        replyUnavailable = false
        await pending.find(replyingTo: replyingTo)
        guard review === pending, visible, !Task.isCancelled else { return }
        if pending.submitImmediately, let target = pending.selection {
            await confirm(target, for: pending, resolver: resolver)
        } else if case .manual = pending.phase {
            showsChoices = true
        }
    }

    func confirm(_ target: CoordinatorReview.Target, for pending: CoordinatorReview,
                 resolver: WorkDeskConversationResolver) async {
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak pending] in
            guard let self, let pending else { return false }
            return self.visible && self.review === pending && self.draft == pending.original
        }
        guard current() else { return }
        let accepted = await pending.send(to: target, ifCurrent: current) { text, recipient, roster in
            await CoordinatorDispatch.submit(text: text, in: id, task: target.task, to: recipient,
                roster: roster, resolver: resolver, isCurrent: current, onStart: { self.sendingVM = $0 })
        }
        guard review === pending else { return }
        showsChoices = false
        if accepted {
            review = nil
            replyingTo = nil
            if draft == pending.original { draft = "" }
            if visible { await reload() }
        } else {
            sendingVM = nil
        }
    }
}
