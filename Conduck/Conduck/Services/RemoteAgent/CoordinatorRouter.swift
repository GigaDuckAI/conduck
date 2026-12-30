// SPDX-License-Identifier: Apache-2.0

// A routing decision is scoped to the exact visible Coordinator chat, task
// snapshots and eligible connections. The same choice table powers the app
// and voice shortcut. Neither the gateway IDs nor last replies leave here.

import Foundation

@MainActor
enum CoordinatorRouter {
    static func route(text: String, roster: CoordinatorRoster,
                      context: CoordinatorTaskContext, clarification: String? = nil,
                      client: CoordinatorClient = .init()) async throws -> CoordinatorRoute? {
        let table = try Table(roster: roster, context: context)
        guard let token = roster.token else { throw CoordinatorClientError.unauthorized }
        try Task.checkCancellation()
        let decision = try await client.decide(
            text: text, roles: roster.eligible.compactMap(\.role),
            tasks: table.topics, token: token, configuration: roster.configuration, clarification: clarification
        )
        guard let route = table.resolve(decision, clarifying: clarification != nil) else { return nil }
        return agreesWithNames(route, text: clarification ?? text, roster: roster) ? route : nil
    }

    /// The provider chooses among roles and can miss an explicit local
    /// address. A conflicting name can veto the result, never authorize one.
    static func agreesWithNames(_ route: CoordinatorRoute, text: String, roster: CoordinatorRoster) -> Bool {
        guard roster.eligible.indices.contains(route.gatewayIndex) else { return false }
        let destination = roster.eligible[route.gatewayIndex].ref
        func words(_ input: String) -> String {
            // A Latin name can be embedded in Japanese or Chinese without
            // spaces. Keep whole Latin words so Pi never matches "picture".
            input.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
                .replacingOccurrences(of: #"([\p{Han}\p{Hiragana}\p{Katakana}])"#,
                                      with: " $1 ", options: .regularExpression)
                .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        }
        let message = " " + words(text) + " "
        for candidate in roster.candidates where candidate.ref != destination {
            // Keep recognizing the original provider after a user renames
            // their connection. A name can veto a route, never select one.
            var labels = [candidate.name, candidate.savedName, candidate.voiceName]
            if case .builtin(let backend) = candidate.ref { labels.append(backend.displayName) }
            for name in labels {
                let key = words(name)
                guard !key.isEmpty else { continue }
                if message.contains(" " + key + " ") { return false }
            }
        }
        return true
    }

    struct Table {
        private let gatewayCount: Int
        private let tasks: [CoordinatorTaskRef]
        private let automatic: Bool
        private let scored: Bool
        let topics: [CoordinatorClient.Topic]
        var count: Int { gatewayCount + topics.count }

        init(roster: CoordinatorRoster, context: CoordinatorTaskContext) throws {
            guard roster.issue == nil, context.valid else { throw CoordinatorClientError.invalidInput }
            let choices = roster.eligible
            gatewayCount = choices.count
            let inputs = context.tasks.compactMap { task -> (CoordinatorTaskRef, CoordinatorClient.Topic)? in
                guard let index = choices.firstIndex(where: { $0.ref.rawString == task.backend }),
                      let seal = task.ref.seal,
                      CoordinatorTasks.seal(id: task.ref.conversationID, snapshot: choices[index].snapshot) == seal else {
                    return nil
                }
                return (task.ref, .init(index: index, opening: task.opening, active: task.active))
            }.prefix(25 - choices.count)
            tasks = inputs.map(\.0)
            topics = inputs.map(\.1)
            // Omitting a task (removed, changed or outside the label budget)
            // can make an ambiguous request look deceptively unambiguous.
            scored = roster.configuration.supportsAutomatic
            automatic = scored && roster.automatic && !context.hasUnresolvedTasks && tasks.count == context.tasks.count
        }

        func resolve(_ decision: CoordinatorClient.Decision?, clarifying: Bool = false) -> CoordinatorRoute? {
            guard let decision, (0..<count).contains(decision.index) else { return nil }
            // Only a Decisions response has comparable scores. Chat choices
            // always require confirmation, even if a model claims certainty.
            let canSend: Bool
            if scored {
                let minimum = clarifying ? 0.95 : (tasks.isEmpty ? 0.80 : 0.90)
                guard let score = decision.probability, (minimum...1).contains(score) else { return nil }
                canSend = !clarifying && automatic && score >= 0.95
            } else {
                guard decision.probability == nil else { return nil }
                canSend = false
            }
            let position = decision.index - gatewayCount
            guard position >= 0 else {
                return .init(gatewayIndex: decision.index, task: nil, canSendAutomatically: canSend)
            }
            let topic = topics[position]
            // If two jobs have identical first words, a confident score
            // cannot tell which one the user meant. Let them choose.
            let matches = topics.filter { $0.index == topic.index && $0.opening == topic.opening }
            guard matches.count == 1 else { return nil }
            return .init(gatewayIndex: topic.index, task: tasks[position], canSendAutomatically: canSend)
        }
    }
}
