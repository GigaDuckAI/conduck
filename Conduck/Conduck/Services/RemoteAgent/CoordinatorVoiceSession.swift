// SPDX-License-Identifier: Apache-2.0

// Each shortcut invocation supplies one utterance. Automatic routing can
// accept a confident first decision after a second, text-free roster check.
// Once a question is asked, only an exact local send command can release
// the unchanged draft, regardless of the user's routing preference.

import CryptoKit
import Foundation

nonisolated enum CoordinatorVoiceResult: Equatable, Sendable {
    case ask([String]), confirm(String), resume(String, CoordinatorTaskRef), sent(String)
    case cancelled, expired, changed, busy, unavailable, failed, empty, noPending
}

@MainActor
final class CoordinatorVoiceSession {
    enum Origin {
        case shortcut
        case inline(matching: CoordinatorPendingStore.Draft?)
    }

    typealias Consult = @MainActor (String?) async throws -> CoordinatorVoiceAdvice
    typealias Clarify = @MainActor (String, String, Data) async throws -> CoordinatorVoiceAdvice
    typealias Send = @MainActor (String, CoordinatorVoiceOption, CoordinatorTaskRef?, Bool) async throws -> UUID

    static let shared = CoordinatorVoiceSession()
    private let store: CoordinatorPendingStore
    private let now: () -> Date
    private let language: () -> AppLanguage
    private var cleanup: Task<Void, Never>?
    private var active: CoordinatorPendingStore.Lease?
    private var invalidated = false

    init(store: CoordinatorPendingStore = .init(),
         now: @escaping () -> Date = { Date() },
         language: @escaping () -> AppLanguage = { AppLocalization.language }) {
        self.store = store
        self.now = now
        self.language = language
    }

    /// Also used before the first lookup and to flag conflicts while editing
    /// a single alias. Whether there are enough roles is a separate question.
    nonisolated static func canUse(_ names: [String]) -> Bool {
        VoiceCommands(language: AppLocalization.language).accepts(names)
    }

    func run(_ input: String, origin: Origin = .shortcut,
             reportPending: (CoordinatorPendingStore.Draft?) -> Void = { _ in },
             consult: Consult, clarify: Clarify? = nil,
             send: Send) async -> CoordinatorVoiceResult {
        guard active == nil else { return .busy }
        let lease: CoordinatorPendingStore.Lease
        do { lease = try store.acquire() }
        catch CoordinatorPendingStore.Failure.busy { return .busy }
        catch { return .unavailable }
        active = lease
        invalidated = false
        defer {
            reportPending(scheduleCleanup(lease))
            active = nil
        }
        do {
            var pending = try lease.read()
            // A wrist button or a text field was presented for one particular
            // question. A concurrent shortcut may have replaced it. Compare
            // inside the same lease used for dispatch, even for Cancel.
            if case .inline(let expected) = origin, pending != expected { return .changed }
            let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
            let commands = VoiceCommands(language: language())
            let started = now()
            if let draft = pending, !draft.isLive(at: started) {
                try lease.discard()
                pending = nil
                // A short overrun is probably the answer to the last question.
                // An unrelated task hours later should work on its first try.
                let overrun = started.timeIntervalSince(draft.started) - CoordinatorPendingStore.Draft.lifetime
                if overrun < CoordinatorPendingStore.Draft.lateReplyGrace || commands.isControl(text) {
                    return .expired
                }
            }
            guard !text.isEmpty else { return .empty }
            if commands.isCancel(text) {
                guard pending != nil else { return .noPending }
                try lease.discard()
                return .cancelled
            }
            if pending == nil, commands.isControl(text) { return .noPending }

            try Task.checkCancellation()
            // A nil consultation refreshes the paired roster without submitting
            // any text to the decision provider. A changed role, name, account
            // or order invalidates the question before we interpret the answer.
            let advice = try await consult(pending == nil ? text : nil)
            guard !invalidated, !Task.isCancelled else { throw CancellationError() }
            if pending != nil, advice.suggestion != nil || advice.task != nil || advice.automatic {
                throw CoordinatorVoiceProblem.changed
            }
            var continuation = pending?.continuation
            if let task = advice.task {
                guard let index = advice.suggestion, advice.options.indices.contains(index) else {
                    throw CoordinatorVoiceProblem.changed
                }
                continuation = .init(recipient: advice.options[index].ref, task: task)
            }
            guard language() == commands.language,
                  let stamp = commands.stamp(advice, original: pending?.text ?? text, continuation: continuation),
                  pending.map({ $0.stamp == stamp }) ?? true else {
                try lease.discard()
                return .changed
            }
            let draft = pending ?? CoordinatorPendingStore.Draft(started: started, text: text, stamp: stamp,
                                                                 continuation: continuation)
            guard draft.isLive(at: now()) else { return .expired }
            let names = advice.options.map(\.name)
            guard pending != nil else {
                if advice.automatic, let index = advice.suggestion, advice.options.indices.contains(index),
                   commands.mayRouteAutomatically(text, names: names) {
                    // This is a settings refresh only. It also checks that
                    // the paired phone still allows automatic routing.
                    let fresh = try await consult(nil)
                    guard !invalidated, !Task.isCancelled else { throw CancellationError() }
                    guard draft.isLive(at: now()) else { return .expired }
                    guard language() == commands.language, fresh.suggestion == nil, !fresh.automatic,
                          fresh.task == nil,
                          commands.stamp(fresh, original: text, continuation: continuation) == stamp else {
                        throw CoordinatorVoiceProblem.changed
                    }
                    return await dispatch(draft, to: advice.options[index], automatic: true, send: send)
                }
                try lease.save(draft)
                return prompt(advice)
            }

            let answer = commands.interpret(text, names: names)
            // A proposed follow-up needs the selected thread's own history.
            // Never transfer it, turn it into a new task, or let a clue
            // silently replace the thread that the user just reviewed.
            if let continuation {
                guard let expected = advice.options.firstIndex(where: { $0.ref == continuation.recipient }) else {
                    throw CoordinatorVoiceProblem.changed
                }
                guard case .send(let index) = answer, index == expected else {
                    return .resume(names[expected], continuation.task)
                }
            }
            switch answer {
            case .send(let index):
                let option = advice.options[index]
                // Consume before yielding to the app. A failed or interrupted
                // send belongs to the normal chat recovery path, never another
                // invocation of the shortcut.
                try lease.consume()
                return await dispatch(draft, to: option, automatic: false, send: send)
            case .choose(let index):
                return .confirm(names[index])
            case .ask:
                return .ask(names)
            case .clue:
                guard let clarify else { return .ask(names) }
                // The consulting device checks this stamp before sharing the
                // clue. Even a successful reply is only another suggestion.
                let updated = try await clarify(draft.text, text, advice.stamp)
                guard !invalidated, !Task.isCancelled else { throw CancellationError() }
                guard draft.isLive(at: now()) else { return .expired }
                guard language() == commands.language, updated.task == nil, !updated.automatic,
                      commands.stamp(updated, original: draft.text) == stamp else {
                    try lease.discard()
                    return .changed
                }
                return prompt(updated)
            }
        } catch {
            // A cancellation message promises that a later command cannot
            // claim this draft, even if a provider rather than the person
            // interrupted a second invocation.
            if invalidated || Task.isCancelled || error is CancellationError {
                do { try lease.discard(); return .cancelled }
                catch { return .unavailable }
            }
            if case CoordinatorPendingStore.Failure.corrupt = error { return .changed }
            guard let problem = error as? CoordinatorVoiceProblem else { return .unavailable }
            switch problem {
            case .changed, .names, .setup:
                try? lease.discard()
                return problem == .changed ? .changed : .unavailable
            case .connection, .service, .context:
                return .unavailable
            }
        }
    }

    private func dispatch(_ draft: CoordinatorPendingStore.Draft, to option: CoordinatorVoiceOption,
                          automatic: Bool, send: Send) async -> CoordinatorVoiceResult {
        do {
            _ = try await send(draft.text, option, draft.continuation?.task, automatic)
            return .sent(option.name)
        } catch CoordinatorVoiceProblem.changed {
            // Adapters use this only before accepting a turn. An ambiguous
            // failure after acceptance always directs the user back to Chat.
            return .changed
        } catch {
            return .failed
        }
    }

    private func prompt(_ advice: CoordinatorVoiceAdvice) -> CoordinatorVoiceResult {
        if let index = advice.suggestion, advice.options.indices.contains(index) {
            if let task = advice.task { return .resume(advice.options[index].name, task) }
            return .confirm(advice.options[index].name)
        }
        return .ask(advice.options.map(\.name))
    }

    /// Settings changes can cancel a consultation even while awaiting a reply.
    func cancel() {
        invalidated = true
        cleanup?.cancel()
        guard active != nil || store.hasFile else { return }
        if let lease = active ?? (try? store.acquire()) { try? lease.discard() }
    }

    /// A killed or suspended shortcut cannot run a timer. Launch, foreground
    /// and every invocation apply the same deadline before using any words.
    func sweep() {
        guard active == nil, store.hasFile, let lease = try? store.acquire() else { return }
        scheduleCleanup(lease)
    }

    @discardableResult
    private func scheduleCleanup(_ lease: CoordinatorPendingStore.Lease) -> CoordinatorPendingStore.Draft? {
        cleanup?.cancel()
        guard let draft = try? lease.read() else { return nil }
        let current = now()
        guard draft.isLive(at: current) else {
            try? lease.discard()
            return nil
        }
        let remaining = CoordinatorPendingStore.Draft.lifetime - current.timeIntervalSince(draft.started)
        cleanup = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            self?.sweep()
        }
        return draft
    }
}

/// Spoken commands use the same localized template as the prompt. Reserve all
/// supported command shapes so a stale confirmation cannot become a new task
/// after changing interface language. Only the current language can authorize.
private nonisolated struct VoiceCommands {
    enum Action { case send(Int), choose(Int), ask, clue }

    let language: AppLanguage
    private let cancel: String
    private let command: String
    private let controls: [(cancel: String, prefix: String, suffix: String)]
    private static let slot = "⌘"

    init(language: AppLanguage) {
        self.language = language
        let templates = AppLanguage.allCases.map { language in
            let bundle = AppLocalization.bundle(for: language, in: .main)
            let cancel = String(localized: "coordinator.voice.cancel", defaultValue: "Cancel",
                                bundle: bundle, locale: language.locale)
            let command = String(localized: "coordinator.voice.sendTo", defaultValue: "Send to \(Self.slot)",
                                 bundle: bundle, locale: language.locale)
            return (language: language, cancel: Self.normalized(cancel), command: Self.normalized(command))
        }
        let active = templates.first { $0.language == language }
        cancel = active?.cancel ?? ""
        command = active?.command ?? ""
        controls = templates.compactMap { template in
            let parts = template.command.components(separatedBy: Self.slot)
            guard parts.count == 2 else { return nil }
            return (template.cancel, parts[0], parts[1])
        }
    }

    /// The local seal binds names and concrete destinations even if a stale
    /// peer accidentally returns the same roster stamp with different options.
    /// Only the digest is retained. A fresh task can change its recipient
    /// before confirmation. A follow-up also binds the exact accepted tail.
    func stamp(_ advice: CoordinatorVoiceAdvice, original: String,
               continuation: CoordinatorPendingStore.Continuation? = nil) -> Data? {
        guard advice.stamp.count == 32, advice.options.count >= 2,
              Set(advice.options.map(\.ref)).count == advice.options.count,
              advice.options.allSatisfy({ !$0.ref.isEmpty && $0.destination.count == 32 }),
              accepts(advice.options.map(\.name)) else { return nil }
        var digest = SHA256()
        digest.update(data: advice.stamp)
        digest.update(data: Data(language.rawValue.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let options = try? encoder.encode(advice.options),
              let task = try? encoder.encode(continuation) else { return nil }
        digest.update(data: options)
        digest.update(data: task)
        digest.update(data: Data(original.utf8))
        return Data(digest.finalize())
    }

    func accepts(_ names: [String]) -> Bool {
        let aliases = names.map(Self.normalized)
        guard !names.isEmpty, command.components(separatedBy: Self.slot).count == 2, !cancel.isEmpty,
              names.allSatisfy(CoordinatorVoiceOption.canSpeak),
              aliases.allSatisfy({ !$0.isEmpty && !isControl($0) && !Self.isStop($0) }) else { return false }
        // "Beacon please" and "Beacon no" cannot be other gateways beside
        // "Beacon". A transcriber losing a pause could otherwise turn a
        // courtesy or a correction into permission for a different recipient.
        let keys = Set(aliases.map(Self.spokenKey))
        guard keys.count == aliases.count else { return false }
        let suffixes = Self.responses.map(Self.spokenKey)
        return aliases.allSatisfy { alias in
            let key = Self.spokenKey(alias)
            return !suffixes.contains(where: { keys.contains(key + $0) })
                && keys.isDisjoint(with: suggestions(for: alias).map(Self.spokenKey))
        }
    }

    // Conservative collision check only. Never use a lossy key to authorize.
    private static func spokenKey(_ alias: String) -> String {
        alias.folding(options: .widthInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    func isCancel(_ input: String) -> Bool { Self.normalized(input) == cancel }

    // A late name, correction or objection is not an implicit new request.
    func mayRouteAutomatically(_ input: String, names: [String]) -> Bool {
        let text = Self.normalized(input)
        guard !text.isEmpty, !isControl(input), !Self.isStop(text) else { return false }
        return names.allSatisfy {
            let alias = Self.normalized($0)
            return text != alias && !suggestions(for: alias).contains(text)
        }
    }

    func isControl(_ input: String) -> Bool {
        let text = Self.normalized(input).trimmingCharacters(in: CharacterSet(charactersIn: "?？¿"))
        if Self.responses.contains(text) { return true }
        return controls.contains { control in
            text == control.cancel
                || (!control.prefix.isEmpty && (text.hasPrefix(control.prefix)
                    || text == control.prefix.trimmingCharacters(in: .whitespaces)))
                || (!control.suffix.isEmpty && text.hasSuffix(control.suffix))
        }
    }

    func interpret(_ input: String, names: [String]) -> Action {
        let text = Self.normalized(input)
        let aliases = names.map(Self.normalized)
        for (index, alias) in aliases.enumerated() {
            if text == command.replacingOccurrences(of: Self.slot, with: alias) { return .send(index) }
            // Dictation may insert a gap between scripts in a mixed-language
            // command. Permit only that boundary, never a partial name.
            if language == .chinese || language == .japanese,
               text == Self.normalized(command.replacingOccurrences(of: Self.slot, with: " \(alias) ")) {
                return .send(index)
            }
        }
        guard !isControl(input), !text.contains("?"), !text.contains("？") else { return .ask }
        let choices = aliases.indices.filter { index in
            let alias = aliases[index]
            return text == alias || suggestions(for: alias).contains(text)
        }
        if choices.count == 1, let index = choices.first { return .choose(index) }
        // A non-exact mention can be a correction, a negation, or conflict
        // with a location in the same clue. Never forward the alias to guess.
        if aliases.contains(where: { text.contains($0) }) || Self.isStop(text) { return .ask }
        return .clue
    }

    // Recognition-only variations, never commands and never prompt copy.
    private func suggestions(for name: String) -> [String] {
        switch language {
        case .english:
            ["i mean \(name)", "i meant \(name)", "use \(name)", "use \(name), please",
             "\(name) please", "\(name), please", "the \(name) server", "the \(name) one",
             "\(name) is the one i meant"]
        case .spanish:
            ["me refería a \(name)", "quiero decir \(name)", "usa \(name)", "el servidor de \(name)",
             "el servidor \(name)",
             "\(name), por favor", "\(name) por favor"]
        case .japanese:
            ["\(name)を使ってください", "\(name)を使って", "\(name)のサーバー", "\(name)のことです"]
        case .chinese:
            ["我说的是\(name)", "我想用的是\(name)", "使用\(name)", "用\(name)", "\(name)服务器"]
        }
    }

    private static let responses: Set<String> = [
        "yes", "no", "ok", "okay", "send", "send it", "stop", "wait", "confirm", "never mind",
        "sí", "vale", "enviar", "envíalo", "para", "espera", "确认", "是", "是的", "不", "发送",
        "停止", "等等", "はい", "いいえ", "送信", "止めて", "待って"
    ]

    private static func isStop(_ text: String) -> Bool {
        let words = Set(text.split(whereSeparator: { !$0.isLetter }).map(String.init))
        if !words.isDisjoint(with: ["cancel", "stop", "wait", "never", "unless", "cancelar", "espera", "stopp"]) {
            return true
        }
        return ["don't", "don’t", "do not", "forget it", "not sure", "only if", "キャンセル", "送信しない",
                "やめて", "止めて", "待って", "取消", "别发", "不要发", "停止"].contains { text.contains($0) }
    }

    private static func normalized(_ value: String) -> String {
        let folded = value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        // Dictation adds sentence terminals. Questions and internal punctuation
        // are significant, as are accents and every word in the gateway name.
        let end = folded.lastIndex(where: { !".!。！ ".contains($0) })
        return end.map { String(folded[...$0]) } ?? ""
    }
}
