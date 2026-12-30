// SPDX-License-Identifier: Apache-2.0

// The Coordinator chat routes each task to a real gateway. It has no endpoint.
// Only the owner's task descriptions are candidates for the external decision.
// A transport, server name, token, model identifier or successful file probe
// cannot establish which account, workspace or tools a server can access.

import Foundation

extension Notification.Name {
    nonisolated static let coordinatorSettingsDidChange = Notification.Name("coordinatorSettingsDidChange")
}

nonisolated enum CoordinatorCapability: String, Codable, CaseIterable, Sendable {
    case code, workMail, workCalendar, documents, sales, personal, household, smartHome, web, writing

    static func available(for ref: RemoteAgentRef) -> [Self] {
        if case .builtin(.openrouter) = ref { return [.writing] }
        return allCases
    }

    // Stable model instructions, independent of the interface language.
    fileprivate var task: String {
        switch self {
        case .code: "Software development, coding, repositories, CI, deployment and server logs."
        case .workMail: "Work email."
        case .workCalendar: "Work calendar."
        case .documents: "Company documents."
        case .sales: "Invoices and CRM."
        case .personal: "Personal calendar."
        case .household: "Household notes and shopping lists."
        case .smartHome: "Smart home controls."
        case .web: "Public web search and research."
        case .writing: "General questions, explanations, translation, brainstorming, standalone writing or rewriting."
        }
    }

    var icon: String {
        switch self {
        case .code: "chevron.left.forwardslash.chevron.right"
        case .workMail: "envelope"
        case .workCalendar: "calendar.badge.clock"
        case .documents: "doc.on.doc"
        case .sales: "person.2"
        case .personal: "calendar"
        case .household: "list.bullet"
        case .smartHome: "house"
        case .web: "globe"
        case .writing: "text.quote"
        }
    }

    @MainActor var title: LocalizedStringResource {
        switch self {
        case .code: LocalizedStringResource("coordinator.task.code", defaultValue: "Code & servers", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .workMail: LocalizedStringResource("coordinator.task.workMail", defaultValue: "Work email", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .workCalendar: LocalizedStringResource("coordinator.task.workCalendar", defaultValue: "Work calendar", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .documents: LocalizedStringResource("coordinator.task.documents", defaultValue: "Company documents", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .sales: LocalizedStringResource("coordinator.task.sales", defaultValue: "Invoices & CRM", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .personal: LocalizedStringResource("coordinator.task.personal", defaultValue: "Personal calendar", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .household: LocalizedStringResource("coordinator.task.household", defaultValue: "Home notes & lists", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .smartHome: LocalizedStringResource("coordinator.task.smartHome", defaultValue: "Smart home", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .web: LocalizedStringResource("coordinator.task.web", defaultValue: "Web research", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .writing: LocalizedStringResource("coordinator.task.writing", defaultValue: "Chat & writing", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }
}

nonisolated struct CoordinatorProfile: Codable, Equatable, Sendable {
    static let notesLimit = 320

    var included = false
    var capabilities: Set<CoordinatorCapability> = []
    var notes = ""
    // Optional so profiles saved before voice shortcuts still decode.
    var voiceAlias: String? = nil

    func normalized(for ref: RemoteAgentRef) -> Self {
        var result = self
        let alias = (voiceAlias ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        result.voiceAlias = alias.isEmpty ? nil : alias
        result.capabilities.formIntersection(CoordinatorCapability.available(for: ref))
        result.notes = String(notes.prefix(Self.notesLimit)).trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }

    /// The only profile fields the model receives. Excluded profiles can still
    /// be edited and validated. Inclusion is enforced by the roster.
    func role(for ref: RemoteAgentRef) -> String? {
        let value = normalized(for: ref)
        var parts = CoordinatorCapability.allCases.filter { value.capabilities.contains($0) }.map(\.task)
        if !value.notes.isEmpty { parts.append(value.notes) }
        guard !parts.isEmpty else { return nil }
        if case .builtin(.openrouter) = ref {
            parts.append("Chat only. No tools or access to personal or work data.")
        }
        let role = parts.joined(separator: " ")
        return role.utf8.count <= CoordinatorClient.maxRoleBytes ? role : nil
    }
}

nonisolated struct CoordinatorCandidate: Sendable {
    let snapshot: SettingsManager.RemoteAgentSnapshot
    let name: String
    let profile: CoordinatorProfile
    /// Retain the name a user might type before the roster numbers duplicates.
    let savedName: String

    init(snapshot: SettingsManager.RemoteAgentSnapshot, name: String, profile: CoordinatorProfile,
         savedName: String? = nil) {
        self.snapshot = snapshot
        self.name = name
        self.profile = profile
        self.savedName = savedName ?? name
    }

    var ref: RemoteAgentRef { snapshot.ref }
    var role: String? { profile.role(for: ref) }

    /// Keep a usable spoken default when a display name is too long or
    /// contains punctuation. An explicit spoken name always takes priority.
    var defaultVoiceName: String {
        if case .builtin(let backend) = ref, !CoordinatorVoiceSession.canUse([name]) {
            return backend.displayName
        }
        return name
    }
    var voiceName: String { profile.voiceAlias ?? defaultVoiceName }
}

extension CoordinatorCandidate: @MainActor Identifiable {
    var id: RemoteAgentRef { ref }
}

nonisolated enum CoordinatorIssue: Equatable, Sendable {
    case disabled, noKey, tooFew, tooMany, duplicate
}

/// Ephemeral. Holds actual connection snapshots for comparison before Send.
/// Never persist or print a roster, or pass one to the network client.
nonisolated struct CoordinatorRoster: Sendable {
    let enabled: Bool
    let token: String?
    let candidates: [CoordinatorCandidate]
    let automatic: Bool
    let configuration: CoordinatorConfiguration

    init(enabled: Bool, token: String?, candidates: [CoordinatorCandidate], automatic: Bool = false,
         configuration: CoordinatorConfiguration = .init()) {
        self.enabled = enabled
        self.token = token
        self.configuration = configuration
        self.automatic = automatic && configuration.supportsAutomatic
        // Disambiguate even if a custom gateway already has the numbered name.
        let counts = Dictionary(grouping: candidates, by: { Self.key($0.name) }).mapValues(\.count)
        var used = Set(counts.keys)
        var numbers: [String: Int] = [:]
        self.candidates = candidates.map { candidate in
            let key = Self.key(candidate.name)
            guard counts[key, default: 0] > 1 else { return candidate }
            var name: String
            repeat {
                numbers[key, default: 0] += 1
                name = "\(candidate.name) · \(numbers[key, default: 0])"
            } while !used.insert(Self.key(name)).inserted
            return CoordinatorCandidate(snapshot: candidate.snapshot, name: name, profile: candidate.profile,
                                        savedName: candidate.savedName)
        }
    }

    private static func key(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    var hasKey: Bool {
        guard configuration.isValid, let token else { return false }
        if configuration.auth == .none { return token.isEmpty }
        return !token.isEmpty && token.utf8.allSatisfy { (33...126).contains($0) }
    }

    var eligible: [CoordinatorCandidate] {
        candidates.filter { $0.profile.included && $0.role != nil }
    }

    @MainActor var issue: CoordinatorIssue? {
        guard enabled else { return .disabled }
        guard hasKey else { return .noKey }
        return selectionIssue
    }

    @MainActor var selectionIssue: CoordinatorIssue? {
        let choices = eligible
        guard choices.count >= 2 else { return .tooFew }
        guard choices.count <= CoordinatorClient.maxRoleCount else { return .tooMany }
        guard Set(choices.map(\.ref)).count == choices.count,
              Set(choices.compactMap(\.role).map(Self.key)).count == choices.count else { return .duplicate }
        return nil
    }

    /// A slot can be reused. Match the precise destinations, the roles that
    /// earned the suggestion and the names the user reviewed, in option order.
    @MainActor func stillMatches(_ current: Self) -> Bool {
        guard issue == nil, current.issue == nil, configuration == current.configuration,
              token == current.token, automatic == current.automatic else { return false }
        let original = eligible
        let live = current.eligible
        return original.count == live.count && zip(original, live).allSatisfy { a, b in
            a.profile == b.profile && a.name == b.name && a.savedName == b.savedName
                && a.snapshot.hasSameDispatchDestination(as: b.snapshot)
        }
    }
}
