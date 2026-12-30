// SPDX-License-Identifier: Apache-2.0

// One Send gesture owns one decision and its exact choices. Changing a task,
// gateway or draft invalidates the decision. A reviewed continuation is never
// converted to a new task if its original gateway becomes unavailable.

import Foundation
import Observation

@MainActor @Observable
final class CoordinatorReview: Identifiable {
    typealias Lookup = @MainActor (String, CoordinatorRoster, CoordinatorTaskContext) async throws -> CoordinatorRoute?
    typealias Load = @MainActor () async -> CoordinatorRoster
    typealias Context = @MainActor () async throws -> CoordinatorTaskContext

    nonisolated struct Target: Hashable, Sendable {
        let ref: RemoteAgentRef
        var task: CoordinatorTaskRef? = nil
    }

    enum Phase: Equatable {
        case idle, loading, ready, manual(CoordinatorClientError?), setup(CoordinatorIssue)
        case checking, submitting, stale, rejected, closed
    }

    let id = UUID()
    let original: String
    let text: String
    private(set) var phase: Phase = .idle
    private(set) var selection: Target?
    private(set) var suggested: Target?
    private(set) var choices: [CoordinatorCandidate] = []
    private(set) var tasks: [CoordinatorTask] = []
    private(set) var submitImmediately = false
    private var roster: CoordinatorRoster?
    private var consulted: CoordinatorTaskContext?
    private let load: Load
    private let context: Context
    private let lookup: Lookup

    convenience init(draft: String, group: UUID) {
        self.init(draft: draft, load: {
            await SettingsManager.shared.coordinatorRoster()
        }, context: {
            try await CoordinatorTasks.context(in: group)
        }, lookup: { text, roster, context in
            try await CoordinatorRouter.route(text: text, roster: roster, context: context)
        })
    }

    init(draft: String, load: @escaping Load, context: @escaping Context = { .empty }, lookup: @escaping Lookup) {
        original = draft
        text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        self.load = load
        self.context = context
        self.lookup = lookup
    }

    var selected: CoordinatorCandidate? { choices.first { $0.ref == selection?.ref } }
    var selectedTask: CoordinatorTask? { tasks.first { $0.ref == selection?.task } }
    var busy: Bool { phase == .checking || phase == .submitting }

    func find(replyingTo pinned: CoordinatorTask? = nil) async {
        guard phase == .idle, !Task.isCancelled else { return }
        phase = .loading
        let start = await load()
        guard phase == .loading, !Task.isCancelled else { return }
        if let issue = start.issue {
            phase = .setup(issue)
            return
        }
        let options = start.eligible
        guard !text.isEmpty, text.utf8.count <= CoordinatorClient.maxTextBytes else {
            phase = .rejected
            return
        }
        // The Reply control already named a task. Don't disclose that
        // message to the decision service or guess again on an error.
        if let pinned {
            guard let option = options.first(where: { Self.matches($0, pinned) }) else {
                invalidate()
                return
            }
            roster = start
            choices = options
            tasks = [pinned]
            selection = Target(ref: option.ref, task: pinned.ref)
            submitImmediately = true
            phase = .ready
            return
        }
        // The store fetch can yield to another window disabling Coordinator
        // or changing a role. Never send a stale roster to the provider.
        roster = start
        guard let recent = try? await context(), recent.valid,
              start.stillMatches(await load()), phase == .loading, !Task.isCancelled else {
            invalidate()
            return
        }
        let result: Result<CoordinatorRoute?, CoordinatorClientError>
        do {
            result = .success(try await lookup(text, start, recent))
        } catch {
            result = .failure(error as? CoordinatorClientError ?? .unavailable)
        }
        guard phase == .loading, !Task.isCancelled else { return }
        let now = await load()
        guard phase == .loading, !Task.isCancelled else { return }
        guard start.stillMatches(now) else { invalidate(); return }
        roster = start
        choices = options
        tasks = recent.tasks.filter { task in options.contains { Self.matches($0, task) } }
        consulted = recent
        switch result {
        case .success(let route?) where options.indices.contains(route.gatewayIndex):
            let candidate = options[route.gatewayIndex]
            if let ref = route.task, !tasks.contains(where: { $0.ref == ref && Self.matches(candidate, $0) }) {
                invalidate()
                return
            }
            let target = Target(ref: candidate.ref, task: route.task)
            suggested = target
            selection = target
            submitImmediately = start.automatic && route.canSendAutomatically
            phase = .ready
        case .success(nil): phase = .manual(nil)
        case .success: phase = .manual(.invalidResponse)
        case .failure(let error): phase = .manual(error)
        }
    }

    private static func matches(_ candidate: CoordinatorCandidate, _ task: CoordinatorTask) -> Bool {
        guard let seal = task.ref.seal, candidate.ref.rawString == task.backend else { return false }
        return seal == CoordinatorTasks.seal(id: task.ref.conversationID, snapshot: candidate.snapshot)
    }

    func choose(_ target: Target) {
        guard let candidate = choices.first(where: { $0.ref == target.ref }) else { return }
        if let ref = target.task, !tasks.contains(where: { $0.ref == ref && Self.matches(candidate, $0) }) { return }
        switch phase {
        case .ready, .manual:
            selection = target
            submitImmediately = false
            phase = .ready
        default: break
        }
    }

    func stillMatches(_ current: CoordinatorRoster) -> Bool {
        roster?.stillMatches(current) ?? true
    }

    func invalidate() {
        guard phase != .submitting, phase != .closed else { return }
        phase = .stale
        selection = nil
        choices = []
        tasks = []
        roster = nil
    }

    func send(to displayed: Target, ifCurrent: () -> Bool,
              submit: (String, CoordinatorCandidate, CoordinatorRoster) async -> Bool) async -> Bool {
        guard phase == .ready, let roster, let selected, displayed == selection else { return false }
        phase = .checking
        // A late incoming turn can change the referent while the router is
        // running. Only explicit task choices can outlive that focus change.
        if submitImmediately, let consulted, (try? await context()) != consulted {
            invalidate()
            return false
        }
        let now = await load()
        guard phase == .checking, !Task.isCancelled, ifCurrent(), roster.stillMatches(now) else {
            invalidate()
            return false
        }
        phase = .submitting
        let accepted = await submit(text, selected, roster)
        phase = accepted ? .closed : .rejected
        return accepted
    }
}
