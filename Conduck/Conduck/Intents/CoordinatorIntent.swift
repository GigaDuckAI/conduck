// SPDX-License-Identifier: Apache-2.0

// A separate Shortcuts action so an existing Record Audio → GigaAction
// workflow and its audio recovery route can never consume an unsent draft.
// Dictate Text or Ask Each Time supplies one utterance per invocation. The
// native result also works without speech. A returned dialog would let Siri
// repeat a prompt the configured voice has already played.

#if os(iOS) || os(watchOS)
import AppIntents
import SwiftUI

#if os(watchOS)
private typealias CoordinatorDevice = CoordinatorWatchAction
#else
private typealias CoordinatorDevice = CoordinatorPhoneAction
#endif

struct CoordinatorIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource {
        LocalizedStringResource("coordinator.voice.action", defaultValue: "Ask Coordinator", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }
    static var description: IntentDescription {
        IntentDescription(LocalizedStringResource("coordinator.voice.description", defaultValue: "Ask in Coordinator using OpenRouter. Run again to clarify or confirm when prompted.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
    }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }
    #if os(watchOS)
    static var supportedModes: IntentModes { [.foreground(.immediate)] }
    #else
    static var supportedModes: IntentModes { [.background] }
    #endif

    @Parameter(title: LocalizedStringResource("coordinator.voice.input", defaultValue: "Request or clarification", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var request: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ShowsSnippetView {
        CoordinatorDevice.stopSpeaking()
        let presentation = CoordinatorShortcutPresentation()
        let card = await presentation.perform(request)
        return .result(value: card.text, view: CoordinatorShortcutSnippet(card: card))
    }
}

/// One invocation owns one set of diagnostics and exactly one speech attempt.
/// The pending draft stays in the session. A transient failure cannot turn
/// into a default-gateway send, a second decision, or an audio retry.
@MainActor
final class CoordinatorShortcutPresentation {
    private(set) var sentConversationID: UUID?
    private(set) var pendingDraft: CoordinatorPendingStore.Draft?
    private var shouldSpeak = false
    private var issue: CoordinatorVoiceProblem?
    private var followUp = false
    private var stamp: Data?
    private var context = CoordinatorTaskContext.empty
    #if os(watchOS)
    private var voiceStamp: Data?
    var showInlineQuestion: ((CoordinatorShortcutCard, CoordinatorPendingStore.Draft) -> Void)?
    #endif

    private func consult(_ query: CoordinatorVoiceQuery) async throws -> CoordinatorVoiceAdvice {
        do {
            #if os(watchOS)
            guard WatchSettingsReader.shared.isWatchEnabled() else { throw CoordinatorVoiceProblem.setup }
            #endif
            let advice = try await CoordinatorConsultation.advice(query)
            #if os(watchOS)
            voiceStamp = advice.voiceStamp
            #endif
            shouldSpeak = advice.speak
            stamp = advice.stamp
            return advice
        } catch {
            shouldSpeak = false
            issue = error as? CoordinatorVoiceProblem ?? .service
            throw error
        }
    }

    private func consultDraft(_ input: String?) async throws -> CoordinatorVoiceAdvice {
        guard let input else {
            followUp = true
            return try await consult(.roster)
        }
        do {
            context = try await CoordinatorTasks.context(in: ConversationRecord.coordinatorHomeID)
        } catch {
            try Task.checkCancellation()
            issue = .context
            throw CoordinatorVoiceProblem.context
        }
        return try await consult(.draft(input, context: context))
    }

    func perform(_ text: String, showShortcutSheet: Bool = true,
                 matching pending: CoordinatorPendingStore.Draft? = nil) async -> CoordinatorShortcutCard {
        #if os(watchOS)
        let display = CoordinatorWatchResult.shared
        let invocation = showShortcutSheet ? display.begin() : nil
        defer { if let invocation, Task.isCancelled { display.close(ifCurrent: invocation) } }
        if !showShortcutSheet { CoordinatorDevice.stopSpeaking() }
        #else
        let reader = CoordinatorReplyReadout.shared
        let invocation = reader.begin()
        defer { reader.end(invocation) }
        #endif
        await ProSubscriptionStore.shared.awaitInitialAccess(maximumWait: .seconds(3))
        #if os(iOS)
        let approvedVoice = await CoordinatorReplyReadout.approvedVoice()
        #endif
        let origin: CoordinatorVoiceSession.Origin = showShortcutSheet ? .shortcut : .inline(matching: pending)
        let result = await CoordinatorVoiceSession.shared.run(text, origin: origin, reportPending: {
            if !showShortcutSheet { self.pendingDraft = $0 }
        }, consult: { input in
            try await self.consultDraft(input)
        }, clarify: { original, hint, stamp in
            try await self.consult(.clue(original: original, hint: hint, stamp: stamp))
        }, send: { original, recipient, task, automatic in
            // If another device or another window has changed which task
            // is in focus during an automatic decision, ask the user to
            // start again instead of acting on stale conversation context.
            if automatic {
                let live = try? await CoordinatorTasks.context(in: ConversationRecord.coordinatorHomeID)
                guard live == self.context else { throw CoordinatorVoiceProblem.changed }
            }
            guard !Task.isCancelled, let stamp = self.stamp else { throw CoordinatorVoiceProblem.changed }
            #if os(watchOS)
            let id = try await CoordinatorDevice.send(original, to: recipient, resuming: task,
                                                      automatic: automatic, expectedStamp: stamp,
                                                      fromComposer: !showShortcutSheet)
            #else
            let id = try await CoordinatorDevice.send(original, to: recipient, resuming: task,
                                                      automatic: automatic, expectedStamp: stamp,
                                                      replyID: approvedVoice == nil ? nil : invocation.replyID)
            #endif
            self.sentConversationID = id
            #if os(iOS)
            await NotificationPermissions.ensureRequested()
            #endif
            return id
        })
        var card = CoordinatorShortcutCard(result, issue: issue, followUp: followUp, inline: !showShortcutSheet)
        if case .resume(_, let task) = result, let opening = context.tasks.first(where: { $0.ref == task })?.opening {
            card.taskPreview = ReplySanitizer.displayLine(opening, maxLength: 80, fallback: "")
        }
        #if os(watchOS)
        if let invocation {
            guard !Task.isCancelled else { return card }
            if let id = sentConversationID {
                display.sent(to: id, for: invocation)
                return card
            }
            guard display.show(card, for: invocation) else { return card }
        } else if card.isQuestion, let pendingDraft, !Task.isCancelled {
            showInlineQuestion?(card, pendingDraft)
        }
        #else
        guard reader.isCurrent(invocation) else { return card }
        if case .sent = result, let id = sentConversationID, let approvedVoice,
           let playback = await reader.read(invocation, conversationID: id, approved: approvedVoice) {
            card = CoordinatorShortcutCard(result, answered: true)
            card.playback = playback
        }
        #endif
        if shouldSpeak && card.isQuestion && !Task.isCancelled {
            #if os(watchOS)
            let finished = await CoordinatorDevice.speak(card.spokenQuestion, matching: voiceStamp)
            #else
            let finished = await CoordinatorDevice.speak(card.spokenQuestion)
            #endif
            if !finished { card.playback = .silent }
            else if CoordinatorDevice.usedFallback { card.playback = .apple }
            #if os(watchOS)
            if let invocation, !Task.isCancelled && card.playback != .normal { display.show(card, for: invocation) }
            #endif
        }
        return card
    }
}

struct CoordinatorShortcutCard: Sendable {
    enum Playback: Sendable { case normal, apple, silent }
    var playback = Playback.normal
    let title: String
    let detail: String
    // Visible in the native snippet only. Neither the Shortcut's returned
    // text nor the speech provider receives any historical user content.
    var taskPreview: String?
    var names: [String] = []
    private(set) var offeredNames: [String] = []
    var isQuestion = false
    private var spokenNames: [String] = []
    private var repeatPrompt = false
    private var resuming = false
    var symbol = "info.circle"

    static func send(_ name: String) -> String {
        String(localized: "coordinator.voice.sendTo", defaultValue: "Send to \(name)", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }

    init(_ result: CoordinatorVoiceResult, issue: CoordinatorVoiceProblem? = nil,
         followUp: Bool = false, inline: Bool = false, answered: Bool = false) {
        let bundle = AppLocalization.bundle
        let locale = AppLocalization.locale
        let cancel = String(localized: "coordinator.voice.cancel", defaultValue: "Cancel", bundle: bundle, locale: locale)
        func confirmation(_ name: String) -> String {
            let phrase = Self.send(name)
            return inline
                ? String(localized: "coordinator.voice.inlineAgain", defaultValue: "Reply with “\(phrase)” or “\(cancel)”.", bundle: bundle, locale: locale)
                : String(localized: "coordinator.voice.again", defaultValue: "Run again and say “\(phrase)” or “\(cancel)”.", bundle: bundle, locale: locale)
        }
        switch result {
        case .ask(let choices):
            isQuestion = true
            offeredNames = choices
            symbol = "arrow.triangle.branch"
            title = String(localized: "coordinator.voice.which", defaultValue: "Which gateway?", bundle: bundle, locale: locale)
            // Bound the reading time. Never let a long roster make the
            // Shortcut time out, or imply a partial list is exhaustive.
            if choices.count <= 4 { spokenNames = choices }
            if followUp {
                // A request to change the task may have reached this branch.
                // Never imply that a clarification edited the original words.
                repeatPrompt = true
                names = spokenNames
                detail = String(localized: "coordinator.voice.unchanged", defaultValue: "Your original request is unchanged. Say a gateway name, or say “\(cancel)” to start over.", bundle: bundle, locale: locale)
            } else if choices.count == 2 {
                let first = Self.send(choices[0]), second = Self.send(choices[1])
                detail = inline
                    ? String(localized: "coordinator.voice.inlineEither", defaultValue: "Reply with “\(first)”, “\(second)” or “\(cancel)”.", bundle: bundle, locale: locale)
                    : String(localized: "coordinator.voice.either", defaultValue: "Run again and say “\(first)”, “\(second)” or “\(cancel)”.", bundle: bundle, locale: locale)
            } else {
                if choices.count <= 4 { names = choices }
                detail = inline
                    ? String(localized: "coordinator.voice.inlineExample", defaultValue: "Reply with “Send to” followed by the gateway name, or “\(cancel)”.", bundle: bundle, locale: locale)
                    : String(localized: "coordinator.voice.example", defaultValue: "Run again and say “Send to” followed by the gateway name, or “\(cancel)”.", bundle: bundle, locale: locale)
            }
        case .confirm(let name):
            isQuestion = true
            offeredNames = [name]
            spokenNames = [name]
            symbol = "arrow.triangle.branch"
            title = String(localized: "coordinator.voice.confirm", defaultValue: "Send to \(name)?", bundle: bundle, locale: locale)
            detail = confirmation(name)
        case .resume(let name, _):
            isQuestion = true
            offeredNames = [name]
            resuming = true
            spokenNames = [name]
            symbol = "arrowshape.turn.up.left"
            title = String(localized: "coordinator.voice.resume", defaultValue: "Follow up with \(name)?", bundle: bundle, locale: locale)
            detail = confirmation(name)
        case .sent(let name):
            symbol = answered ? "checkmark.circle.fill" : "arrow.up.circle.fill"
            title = answered
                ? String(localized: "coordinator.voice.reply", defaultValue: "Reply from \(name)", bundle: bundle, locale: locale)
                : String(localized: "coordinator.voice.sending", defaultValue: "Sending to \(name)", bundle: bundle, locale: locale)
            detail = String(localized: "coordinator.voice.newChat", defaultValue: "Open Coordinator for the reply.", bundle: bundle, locale: locale)
        case .cancelled, .expired, .changed, .noPending:
            title = String(localized: "coordinator.voice.held", defaultValue: "Nothing sent", bundle: bundle, locale: locale)
            switch result {
            case .cancelled:
                detail = String(localized: "coordinator.voice.cancelled", defaultValue: "Request cancelled.", bundle: bundle, locale: locale)
            case .expired:
                detail = String(localized: "coordinator.voice.expired", defaultValue: "The request expired. Start again.", bundle: bundle, locale: locale)
            case .changed:
                detail = String(localized: "coordinator.voice.changed", defaultValue: "The task or settings changed. Start again.", bundle: bundle, locale: locale)
            default:
                detail = String(localized: "coordinator.voice.noPending", defaultValue: "No pending request on this device. Start again.", bundle: bundle, locale: locale)
            }
        case .busy:
            title = String(localized: "coordinator.voice.busy", defaultValue: "Still working", bundle: bundle, locale: locale)
            detail = String(localized: "coordinator.voice.wait", defaultValue: "Wait for the current request to finish.", bundle: bundle, locale: locale)
        case .failed:
            title = String(localized: "coordinator.voice.failed", defaultValue: "Couldn’t confirm delivery", bundle: bundle, locale: locale)
            detail = String(localized: "coordinator.voice.check", defaultValue: "Check Chats in Conduck before trying again.", bundle: bundle, locale: locale)
        case .empty:
            title = String(localized: "coordinator.voice.empty", defaultValue: "No request received", bundle: bundle, locale: locale)
            detail = inline
                ? String(localized: "coordinator.voice.inlineEmpty", defaultValue: "Type or dictate your request.", bundle: bundle, locale: locale)
                : String(localized: "coordinator.voice.retry", defaultValue: "Run the shortcut again and say your request.", bundle: bundle, locale: locale)
        case .unavailable:
            title = String(localized: "coordinator.voice.unavailable", defaultValue: "Coordinator unavailable", bundle: bundle, locale: locale)
            switch issue {
            case .connection:
                detail = String(localized: "coordinator.voice.phone", defaultValue: "Connect to your paired iPhone and run again.", bundle: bundle, locale: locale)
            case .names:
                detail = String(localized: "coordinator.voice.names", defaultValue: "Choose a short, distinct spoken name for each gateway in Personal AI.", bundle: bundle, locale: locale)
            case .setup:
                detail = String(localized: "coordinator.voice.setup", defaultValue: "Check Pro and Coordinator in Personal AI on your phone or tablet.", bundle: bundle, locale: locale)
            case .changed:
                detail = String(localized: "coordinator.voice.changed", defaultValue: "The task or settings changed. Start again.", bundle: bundle, locale: locale)
            case .context:
                detail = String(localized: "coordinator.voice.contextUnavailable", defaultValue: "Open Coordinator in Conduck to check your recent tasks, then try again.", bundle: bundle, locale: locale)
            default:
                detail = String(localized: "coordinator.voice.offline", defaultValue: "No gateway was contacted. Check OpenRouter and your connection.", bundle: bundle, locale: locale)
            }
        }
    }

    /// Avoid reading a complete send command into a nearby microphone.
    /// The screen can show it exactly. Spoken instructions separate the
    /// gateway names from the command words, even for a single suggestion.
    var spokenQuestion: String {
        guard isQuestion else { return "" }
        let question: String
        if resuming {
            question = String(localized: "coordinator.voice.followUp", defaultValue: "Follow-up for the same task.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        } else if spokenNames.count == 1 {
            question = String(localized: "coordinator.voice.proposed", defaultValue: "Suggested gateway.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        } else {
            question = String(localized: "coordinator.voice.which", defaultValue: "Which gateway?", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
        let cancel = String(localized: "coordinator.voice.cancel", defaultValue: "Cancel", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        let instructions = String(localized: "coordinator.voice.example", defaultValue: "Run again and say “Send to” followed by the gateway name, or “\(cancel)”.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        let list = spokenNames.isEmpty ? "" : spokenNames.joined(separator: ", ") + "."
        return [question, list, repeatPrompt ? detail : instructions].filter { !$0.isEmpty }.joined(separator: " ")
    }

    var text: String {
        let listing = names.isEmpty ? "" : names.joined(separator: ", ") + "."
        return [title, listing, detail].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

struct CoordinatorShortcutSnippet: View {
    let card: CoordinatorShortcutCard
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: card.symbol)
                    .foregroundStyle(colorScheme == .dark ? AppColors.brandAmber : Color.orange)
                    .accessibilityHidden(true)
                Text(verbatim: card.title).font(.headline).fixedSize(horizontal: false, vertical: true)
            }
            if !card.names.isEmpty {
                Text(verbatim: card.names.joined(separator: " · ")).font(.subheadline.weight(.medium))
            }
            if let task = card.taskPreview, !task.isEmpty {
                Text(verbatim: task).font(.subheadline.weight(.medium))
                    .lineLimit(2).privacySensitive()
            }
            Text(verbatim: card.detail).font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            switch card.playback {
            case .normal: EmptyView()
            case .apple:
                Label(LocalizedStringResource("coordinator.voice.apple", defaultValue: "Used the Apple voice", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "speaker.wave.2")
                    .font(.caption).foregroundStyle(.secondary)
            case .silent:
                Label(LocalizedStringResource("coordinator.voice.silent", defaultValue: "Voice unavailable", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "speaker.slash")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(watchOS)
        .padding(.horizontal, 4)
        #else
        .padding(16)
        #endif
    }
}
#endif
