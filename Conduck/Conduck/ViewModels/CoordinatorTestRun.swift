// SPDX-License-Identifier: Apache-2.0

// A routing audition has no conversation, persistence or dispatch dependency.
// The expected destinations live only in this view model. The provider sees
// the same roles and message as it would for a fresh Coordinator request.

import Foundation
import Observation

@MainActor @Observable
final class CoordinatorTestRun {
    struct Sample: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var expected: Int?

        var message: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    struct Result: Equatable {
        let destination: Int?
        let matches: Bool
    }

    enum Failure { case changed, credentials, connection, response }

    let roster: CoordinatorRoster
    var samples: [Sample] { didSet { results = [:]; failure = nil } }
    private(set) var results: [UUID: Result] = [:]
    private(set) var failure: Failure?
    private(set) var running = false
    private(set) var checking: UUID?

    init(roster: CoordinatorRoster) {
        self.roster = roster
        let roles = roster.eligible
        // Prefer tasks owned by just one gateway. For descriptions without
        // presets, leave an editable example blank instead of making up a job.
        var examples = roles.enumerated().map { index, candidate in
            let role = CoordinatorCapability.allCases.first { capability in
                candidate.profile.capabilities.contains(capability) &&
                    roles.lazy.filter { $0.profile.capabilities.contains(capability) }.count == 1
            }
            return Sample(text: role.map { String(localized: $0.sample) } ?? "", expected: index)
        }
        examples = examples.filter { !$0.text.isEmpty } + examples.filter { $0.text.isEmpty }
        let unclear = LocalizedStringResource("coordinator.test.unclear", defaultValue: "No, the other one.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        samples = Array(examples.prefix(2)) + [Sample(text: String(localized: unclear), expected: nil)]
    }

    var requests: [Sample] { samples.filter { !$0.message.isEmpty } }
    var canRun: Bool {
        !running && !requests.isEmpty && requests.allSatisfy { $0.message.utf8.count <= CoordinatorClient.maxTextBytes }
    }

    func run() async {
        await run(load: { await SettingsManager.shared.coordinatorRoster() }) { text, roster, context in
            try await CoordinatorRouter.route(text: text, roster: roster, context: context)
        }
    }

    func run(load: @MainActor () async -> CoordinatorRoster, lookup: CoordinatorReview.Lookup) async {
        guard canRun else { return }
        let batch = requests
        results = [:]
        failure = nil
        running = true
        defer { running = false; checking = nil }
        do {
            for sample in batch {
                checking = sample.id
                guard roster.stillMatches(await load()) else { throw CoordinatorVoiceProblem.changed }
                try Task.checkCancellation()
                let result = try await lookup(sample.message, roster, .empty)
                guard roster.stillMatches(await load()) else { throw CoordinatorVoiceProblem.changed }
                try Task.checkCancellation()
                if let result, !roster.eligible.indices.contains(result.gatewayIndex) || result.task != nil {
                    throw CoordinatorClientError.invalidResponse
                }
                let destination = result?.gatewayIndex
                results[sample.id] = Result(destination: destination, matches: destination == sample.expected)
            }
        } catch is CancellationError {
            return
        } catch CoordinatorVoiceProblem.changed {
            results = [:]
            failure = .changed
        } catch CoordinatorClientError.unauthorized {
            failure = .credentials
        } catch CoordinatorClientError.invalidResponse {
            failure = .response
        } catch {
            failure = .connection
        }
    }
}

private extension CoordinatorCapability {
    @MainActor var sample: LocalizedStringResource {
        switch self {
        case .code: LocalizedStringResource("coordinator.test.code", defaultValue: "Check yesterday’s server logs for errors.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .workMail: LocalizedStringResource("coordinator.test.mail", defaultValue: "Summarize my unread work email.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .workCalendar: LocalizedStringResource("coordinator.test.workCalendar", defaultValue: "What’s on my work calendar tomorrow?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .documents: LocalizedStringResource("coordinator.test.documents", defaultValue: "Find the travel policy in our company documents.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .sales: LocalizedStringResource("coordinator.test.sales", defaultValue: "Which invoices are overdue?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .personal: LocalizedStringResource("coordinator.test.personal", defaultValue: "Check my personal calendar for Sunday.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .household: LocalizedStringResource("coordinator.test.household", defaultValue: "What’s on my shopping list?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .smartHome: LocalizedStringResource("coordinator.test.home", defaultValue: "Are the kitchen lights on?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .web: LocalizedStringResource("coordinator.test.web", defaultValue: "Search the web for the latest space news.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .writing: LocalizedStringResource("coordinator.test.writing", defaultValue: "Write a short poem about the sea.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }
}
