// SPDX-License-Identifier: Apache-2.0

// One short-lived opportunity in the active main window. An interruption
// discards it. A quiet screen, a new visit or closing a sheet cannot create
// another one. The persistent, cross-window limit lives in AppReviewUsage.

import SwiftUI

@MainActor @Observable
final class AppReviewSession {
    enum Milestone {
        case reply, playback, workSave

        var quietPeriod: Duration {
            switch self {
            case .reply: .seconds(25)
            case .playback, .workSave: .seconds(8)
            }
        }
    }

    struct Opportunity: Equatable {
        let id = UUID()
        let owner: UUID
        let milestone: Milestone
    }

    private(set) var pending: Opportunity?
    private var accepting = false

    func beginVisit(eligible: Bool) {
        pending = nil
        accepting = eligible
    }

    func endVisit() {
        accepting = false
        pending = nil
    }

    func completed(_ milestone: Milestone, owner: UUID) {
        guard accepting else { return }
        pending = Opportunity(owner: owner, milestone: milestone)
    }

    func cancel(owner: UUID? = nil) {
        guard let pending, owner == nil || pending.owner == owner else { return }
        self.pending = nil
    }

    /// The store lookup may suspend. A tap, a window change, or a more recent
    /// completion during that lookup must invalidate only the original request.
    func requestIfQuiet(
        _ opportunity: Opportunity,
        canPresent: () -> Bool,
        isProduction: () async -> Bool,
        request: () -> Void
    ) async {
        guard !Task.isCancelled, pending == opportunity else { return }
        guard canPresent() else { cancel(); return }
        let production = await isProduction()
        guard !Task.isCancelled, pending == opportunity else { return }
        guard production else { endVisit(); return }
        guard canPresent() else { cancel(); return }
        endVisit()
        request()
    }
}

/// A reply can land on either side of the live handle's teardown. Remember
/// only the ID of the local turn seen here. Initial history, a remote sync
/// and a provisional streaming bubble cannot produce a match on their own.
struct AppReviewReplyTracker {
    private var expected: UUID?

    mutating func observe(active: Bool, live: UUID?, delivered: UUID?) -> Bool {
        guard active else { expected = nil; return false }
        if let live { expected = live }
        guard let delivered, delivered == expected else { return false }
        expected = nil
        return true
    }
}

struct AppReviewChatActivity: ViewModifier {
    let active: Bool
    let atBottom: Bool
    let liveReplyID: UUID?
    let latest: MessageRecord?
    let speaker: ThreadSpeaker
    var savedToWork: UUID? = nil

    @Environment(AppReviewSession.self) private var session: AppReviewSession?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appearsActive) private var appearsActive
    @State private var owner = UUID()
    @State private var tracker = AppReviewReplyTracker()

    private var visible: Bool { active && appearsActive && scenePhase == .active }

    private func offer(_ milestone: AppReviewSession.Milestone) {
        guard visible, speaker.state == .idle else { return }
        #if os(iOS)
        guard ThreadCoverage.isThreadExposed else { return }
        #endif
        session?.completed(milestone, owner: owner)
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: liveReplyID, initial: true) { _, live in
                guard visible, let live else { return }
                _ = tracker.observe(active: true, live: live, delivered: nil)
            }
            .onChange(of: latest?.id) { _, _ in
                session?.cancel(owner: owner)
                if tracker.observe(active: visible, live: liveReplyID,
                                   delivered: latest?.role == "agent" ? latest?.id : nil),
                   atBottom {
                    offer(.reply)
                }
            }
            .onChange(of: speaker.finishedPlaybackCount) { _, _ in offer(.playback) }
            .onChange(of: savedToWork) { _, id in
                if id != nil { offer(.workSave) }
            }
            .onChange(of: visible) { _, shown in if !shown { leave() } }
            .onDisappear { leave() }
    }

    private func leave() {
        tracker = AppReviewReplyTracker()
        session?.cancel(owner: owner)
    }
}
