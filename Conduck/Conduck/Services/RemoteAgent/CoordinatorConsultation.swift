// SPDX-License-Identifier: Apache-2.0

// The phone owns the roles and routing settings. A Watch may ask the paired
// phone for a recommendation or a fresh roster over the interactive channel.
// The phone cannot send a chat on this channel. Only the original device
// selects its recent task openings, holds any pending request, interprets
// a confirmation and owns dispatch. No gateway replies cross this channel.
// There is no deferred transfer or retry if the phone is unavailable.

import Foundation
#if os(watchOS)
import WatchConnectivity
#else
import CryptoKit
#endif

nonisolated enum CoordinatorVoiceProblem: String, Error, Codable, Sendable {
    case setup, names, changed, connection, service, context
}

nonisolated enum CoordinatorVoiceQuery: Codable, Equatable, Sendable {
    case roster
    case draft(String, context: CoordinatorTaskContext = .empty)
    case clue(original: String, hint: String, stamp: Data)

    // Bounded even after JSON escaping, with headroom on the interactive
    // Watch channel. Never clip a message to fit a transport.
    var valid: Bool {
        func validText(_ value: String) -> Bool {
            value.utf8.count <= 16_000 && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        switch self {
        case .roster: return true
        case .draft(let text, let context): return validText(text) && context.valid
        case .clue(let text, let hint, let stamp):
            return validText(text) && validText(hint) && stamp.count == 32
        }
    }

    /// Validate on both ends. A restored or mismatched task must never be
    /// accepted as a fresh conversation or sent to a different gateway.
    func accepts(_ advice: CoordinatorVoiceAdvice) -> Bool {
        guard let index = advice.suggestion else { return advice.task == nil && !advice.automatic }
        guard advice.options.indices.contains(index) else { return false }
        switch self {
        case .roster: return false
        case .clue: return advice.task == nil && !advice.automatic
        case .draft(_, let context):
            guard !advice.automatic || !context.hasUnresolvedTasks else { return false }
            guard let task = advice.task else { return true }
            let recipient = advice.options[index]
            return task.seal == CoordinatorTasks.seal(id: task.conversationID, destination: recipient.destination)
                && context.tasks.contains { $0.ref == task && $0.backend == recipient.ref }
        }
    }

    /// Two devices may have engaged different tasks before a sync. A known
    /// conflict asks for confirmation even if the answer suggested starting
    /// a new task. Never substitute the phone's conversation or require
    /// iCloud for a wrist-only task.
    func permitsAutomaticRouting(phone: CoordinatorTaskContext?) -> Bool {
        guard case .draft(_, let wrist) = self, wrist.valid, !wrist.hasUnresolvedTasks,
              let phone, phone.valid, !phone.hasUnresolvedTasks else { return false }
        guard let active = phone.tasks.first(where: \.active) else { return true }
        return wrist.tasks.first(where: \.active)?.ref == active.ref
    }
}

nonisolated struct CoordinatorVoiceWire: Codable, Sendable {
    static let kind = "coordinator-advice-v2"
    // Display hint only. The phone must still validate each request live.
    static let watchAvailabilityFlag = "coordinator.voice.available.v1"
    static let responseWindow: TimeInterval = 7
    private static let maxBytes = 48_000

    let id: UUID
    let query: CoordinatorVoiceQuery
    let created: Date

    init(id: UUID, query: CoordinatorVoiceQuery, created: Date = Date()) {
        self.id = id
        self.query = query
        self.created = created
    }

    // A disconnected phone can receive earlier interactive requests on
    // reconnection, after the Watch has already stopped waiting. Reject
    // them before disclosure to the routing provider, including after a cold launch.
    func isCurrent(at now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(created)
        return age >= -2 && age < Self.responseWindow
    }

    func message() throws -> [String: Any] {
        let data = try JSONEncoder().encode(self)
        guard query.valid, data.count <= Self.maxBytes else { throw CoordinatorVoiceProblem.service }
        return ["kind": Self.kind, "payload": data]
    }

    static func decode(_ message: [String: Any]) -> Self? {
        guard message["kind"] as? String == kind, let bytes = message["payload"] as? Data,
              bytes.count <= maxBytes, let packet = try? JSONDecoder().decode(Self.self, from: bytes),
              packet.query.valid, packet.isCurrent() else { return nil }
        return packet
    }

    private struct Reply: Codable {
        let id: UUID
        let advice: CoordinatorVoiceAdvice?
        let problem: CoordinatorVoiceProblem?
    }

    func reply(_ result: Result<CoordinatorVoiceAdvice, CoordinatorVoiceProblem>) -> [String: Any] {
        let response: Reply
        switch result {
        case .success(let advice): response = Reply(id: id, advice: advice, problem: nil)
        case .failure(let problem): response = Reply(id: id, advice: nil, problem: problem)
        }
        guard let data = try? JSONEncoder().encode(response), data.count <= Self.maxBytes else { return [:] }
        return ["kind": Self.kind, "payload": data]
    }

    @MainActor
    func receive(_ message: [String: Any]) throws -> CoordinatorVoiceAdvice {
        guard query.valid, isCurrent(), message["kind"] as? String == Self.kind, let data = message["payload"] as? Data,
              data.count <= Self.maxBytes, let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.id == id else { throw CoordinatorVoiceProblem.connection }
        if let problem = reply.problem { throw problem }
        guard let advice = reply.advice, advice.stamp.count == 32,
              (2...24).contains(advice.options.count),
              advice.options.allSatisfy({ RemoteAgentRef(rawString: $0.ref)?.rawString == $0.ref &&
                  CoordinatorVoiceOption.canSpeak($0.name) && $0.destination.count == 32 }),
              Set(advice.options.map(\.ref)).count == advice.options.count,
              query.accepts(advice) else { throw CoordinatorVoiceProblem.connection }
        return advice
    }
}

@MainActor
enum CoordinatorConsultation {
    #if os(watchOS)
    /// On a cold Shortcut launch the session can still be activating.
    /// Wait for that handshake before sending the single routing request.
    static func awaitSessionActivation(
        isActivated: () -> Bool,
        activate: () -> Void,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(50)) },
        maximumAttempts: Int = 40
    ) async throws {
        guard !isActivated() else { return }
        activate()
        for _ in 0..<maximumAttempts {
            if isActivated() { return }
            try await pause()
        }
        guard isActivated() else { throw CoordinatorVoiceProblem.connection }
    }

    static func advice(_ query: CoordinatorVoiceQuery) async throws -> CoordinatorVoiceAdvice {
        try await awaitSessionActivation(
            isActivated: { WCSession.default.activationState == .activated },
            activate: { WatchSessionManager.shared.activate() }
        )
        guard WCSession.default.isReachable else { throw CoordinatorVoiceProblem.connection }
        try Task.checkCancellation()
        let packet = CoordinatorVoiceWire(id: UUID(), query: query)
        let message = try packet.message()
        let call = Task<SendablePlistPayload?, Never> { @MainActor in
            await withCheckedContinuation { completion in
                WCSession.default.sendMessage(message, replyHandler: {
                    completion.resume(returning: SendablePlistPayload($0))
                }, errorHandler: { _ in completion.resume(returning: nil) })
            }
        }
        guard let result = await awaitValue(of: call, deadline: CoordinatorVoiceWire.responseWindow, onDeadline: nil)?.dictionary()
        else { throw CoordinatorVoiceProblem.connection }
        try Task.checkCancellation()
        return try packet.receive(result)
    }
    #else
    typealias Lookup = @MainActor (String, String?, CoordinatorRoster, CoordinatorTaskContext) async throws -> CoordinatorRoute?

    static func advice(_ query: CoordinatorVoiceQuery,
                       permitted: @MainActor () -> Bool = { true }) async throws -> CoordinatorVoiceAdvice {
        try await resolve(query, permitted: permitted, load: { await SettingsManager.shared.coordinatorRoster() },
                          speak: { await SettingsManager.shared.coordinatorSpeaksPrompts() }) {
            draft, hint, roster, context in
            do {
                return try await CoordinatorRouter.route(text: draft, roster: roster, context: context,
                                                         clarification: hint)
            } catch let error as CoordinatorClientError where error != .invalidInput {
                // Keep the draft and let the user name a gateway. Never
                // disclose a failed request to a second provider.
                try Task.checkCancellation()
                return nil
            }
        }
    }

    /// The cached seal must include more than the chosen slot. Changing even
    /// a different gateway's role can change the meaning of a clarification.
    static func stamp(_ options: [CoordinatorVoiceOption], roster: CoordinatorRoster,
                      token: String) throws -> Data {
        let config = roster.configuration
        var parts = ["coordinator.voice.v3", token, roster.automatic ? "automatic" : "review",
                     config.provider.rawValue, config.model, config.baseURL, config.auth.rawValue]
        for (option, candidate) in zip(options, roster.eligible) {
            parts += [option.ref, option.name, option.destination.base64EncodedString(),
                      candidate.name, candidate.role ?? ""]
        }
        return Data(SHA256.hash(data: try JSONEncoder().encode(parts)))
    }

    static func resolve(_ query: CoordinatorVoiceQuery,
                        permitted: @MainActor () -> Bool = { true },
                        load: @MainActor () async -> CoordinatorRoster,
                        speak: @MainActor () async -> Bool,
                        lookup: Lookup) async throws -> CoordinatorVoiceAdvice {
        guard query.valid else { throw CoordinatorVoiceProblem.service }
        try Task.checkCancellation()
        let roster = await load()
        guard permitted(), roster.issue == nil, let token = roster.token else { throw CoordinatorVoiceProblem.setup }
        let choices = roster.eligible
        let options = choices.compactMap(CoordinatorVoiceOption.init(candidate:))
        guard options.count == choices.count, CoordinatorVoiceSession.canUse(options.map(\.name)) else {
            throw CoordinatorVoiceProblem.names
        }
        let stamp = try stamp(options, roster: roster, token: token)
        let route: CoordinatorRoute?
        switch query {
        case .roster: route = nil
        case .draft(let text, let context):
            route = try await lookup(text, nil, roster, context)
        case .clue(let original, let hint, let expected):
            // A changed configuration must never receive a pending draft.
            guard stamp == expected else { throw CoordinatorVoiceProblem.changed }
            route = try await lookup(original, hint, roster, .empty)
        }
        try Task.checkCancellation()
        let speakPrompts = await speak()
        let live = await load()
        guard permitted() else { throw CoordinatorVoiceProblem.setup }
        guard roster.stillMatches(live) else { throw CoordinatorVoiceProblem.changed }
        let advice = CoordinatorVoiceAdvice(options: options, stamp: stamp, suggestion: route?.gatewayIndex,
                                            speak: speakPrompts, task: route?.task,
                                            automatic: roster.automatic && route?.canSendAutomatically == true)
        guard query.accepts(advice) else { throw CoordinatorVoiceProblem.changed }
        return advice
    }

    #if os(iOS)
    static func respond(to packet: CoordinatorVoiceWire) async -> [String: Any] {
        do {
            let authorized: @MainActor () -> Bool = {
                packet.isCurrent() && PhoneSessionManager.shared.isWatchEnabled
            }
            let result = try await advice(packet.query, permitted: authorized)
            var automatic = result.automatic
            if automatic {
                let context = try? await CoordinatorTasks.context(in: ConversationRecord.coordinatorHomeID)
                automatic = packet.query.permitsAutomaticRouting(phone: context)
            }
            let voiceStamp = result.speak ? await CoordinatorVoiceStamp.phone() : nil
            guard authorized() else { return packet.reply(.failure(.setup)) }
            return packet.reply(.success(CoordinatorVoiceAdvice(
                options: result.options, stamp: result.stamp, suggestion: result.suggestion,
                speak: result.speak, voiceStamp: voiceStamp, task: result.task, automatic: automatic
            )))
        } catch { return packet.reply(.failure(error as? CoordinatorVoiceProblem ?? .service)) }
    }
    #endif
    #endif
}
