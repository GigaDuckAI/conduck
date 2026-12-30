// SPDX-License-Identifier: Apache-2.0

// The wrist's Coordinator destination is a view of the same Main chat as
// the shortcut. Each row links to one real task. Neither browsing the mixed
// history nor requesting advice activates a direct-chat capture target.

import SwiftUI

struct WatchCoordinatorChatView: View {
    let shortcutTask: UUID?
    // Secondary topics can be read here or opened as direct tasks. The
    // Watch shortcut and its pending utterance always belong to Main chat.
    var topicID: UUID = ConversationRecord.coordinatorHomeID
    private var isMain: Bool { topicID == ConversationRecord.coordinatorHomeID }

    private struct Entry: Identifiable {
        let task: ConversationRecord
        let message: MessageRecord
        var id: UUID { message.id }
    }

    private typealias Draft = CoordinatorPendingStore.Draft
    private let settings = WatchSettingsReader.shared
    private let service = WatchRecordingService.shared
    private let mailbox = AutoSpeakMailbox.shared
    private let shortcut = CoordinatorWatchResult.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var dimmed
    @State private var speaker = ThreadSpeaker(engine: WatchReplySpeaker())
    @State private var entries: [Entry] = []
    @State private var limit = 24
    @State private var hasEarlier = false
    @State private var loaded = false
    @State private var loadFailed = false
    @State private var refresh = 0
    @State private var atBottom = true
    @State private var status: CoordinatorShortcutCard?
    @State private var pending: Draft?
    @State private var draft = ""
    @State private var submission: Task<Void, Never>?
    @State private var presentingQuestion = false
    @State private var moreChoices = false
    @State private var visible = false
    @FocusState private var editing: Bool

    private var ready: Bool {
        visible && scenePhase == .active && !dimmed && !editing && shortcut.invocation == nil && !service.isCapturing
    }

    private var resolving: Bool { submission != nil && !presentingQuestion }

    var body: some View {
        Group {
            if isMain, case .error(let message) = service.state {
                WatchCaptureMessage(symbolName: "exclamationmark.triangle.fill", tint: .orange, text: message) {
                    // A retryable recording belongs to the launchpad. Its
                    // owner is the only one allowed to discard that audio.
                    if !service.canRetry {
                        Button(LocalizedStringResource("watch.error.dismiss", defaultValue: "Dismiss",
                               locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) {
                            guard case .error(let current) = service.state,
                                  message == current, !service.canRetry else { return }
                            service.dismissError()
                        }
                    }
                }
            } else if let pending {
                review(pending)
            } else if let status {
                ScrollView {
                    CoordinatorShortcutSnippet(card: status)
                    Button(LocalizedStringResource("watch.error.dismiss", defaultValue: "Dismiss",
                          locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) {
                        self.status = nil
                    }
                }
            } else {
                VStack(spacing: 0) {
                    timeline.clipped()
                    if isMain && !dimmed { composer }
                }
            }
        }
        .navigationTitle(Text(LocalizedStringResource("watch.coordinator.title", defaultValue: "Coordinator",
              locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.black, for: .navigationBar)
        .toolbarBackgroundVisibility(.visible, for: .navigationBar)
        .onReceive(NotificationCenter.default.publisher(for: .conversationsDidChange)) { _ in
            refresh += 1
        }
        .task(id: refresh) { await reload() }
        .task(id: pending?.started) { await expirePending() }
        .onAppear { visible = true; syncPending() }
        .onChange(of: shortcut.invocation) { _, value in
            if value == nil {
                syncPending()
            } else {
                speaker.stop()
                if pending == nil { status = nil }
                if presentingQuestion { abandonPresentation() }
            }
        }
        .onChange(of: mailbox.pending) { _, _ in attemptAutoSpeak() }
        .onChange(of: shortcutTask) { _, _ in
            refresh += 1
            attemptAutoSpeak()
        }
        .onChange(of: ready) { _, active in
            if active {
                syncPending()
                speaker.reconcileSystemPauseIfNeeded()
                speaker.autoResumeIfSystemPaused()
                attemptAutoSpeak()
            } else if service.isCapturing || editing || shortcut.card != nil {
                speaker.stop()
            } else if !WatchReplySpeaker.outputRouteSurvivesDim {
                if speaker.state == .loading { speaker.stop() }
                else if speaker.state == .playing { speaker.systemDimPause() }
            }
        }
        .onDisappear {
            visible = false
            speaker.stop()
            abandonPresentation()
        }
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 8) {
                    if loadFailed {
                        Button { refresh += 1 } label: {
                            Label(LocalizedStringResource("watch.coordinator.loadError",
                                  defaultValue: "Couldn’t load the chat.", locale: AppLocalization.locale,
                                  bundle: AppLocalization.resourceBundle), systemImage: "arrow.clockwise")
                        }.font(.caption)
                    } else if !loaded {
                        ProgressView().tint(AppColors.brandAmber)
                    } else if entries.isEmpty {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.title2).foregroundStyle(AppColors.brandAmber)
                        Text(isMain
                            ? LocalizedStringResource("watch.coordinator.empty", defaultValue: "Type or dictate a message. All replies appear here.",
                                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                            : LocalizedStringResource("No conversations yet", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if hasEarlier {
                        Button(LocalizedStringResource("watch.coordinator.earlier",
                            defaultValue: "Load earlier messages", locale: AppLocalization.locale,
                            bundle: AppLocalization.resourceBundle)) {
                            limit += 24
                            refresh += 1
                        }.font(.caption2)
                    }
                    ForEach(entries) { entry in
                        bubble(entry)
                            .onScrollVisibilityChange(threshold: 0.1) { visible in
                                if visible && ready && entry.message.role == "agent"
                                    && entry.message.createdAt == entry.task.lastActivityAt {
                                    ReadStateStore.shared.markViewed(entry.task.id, lastActivityAt: entry.message.createdAt)
                                }
                            }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY < 32
            } action: { _, value in atBottom = value }
            .onChange(of: entries.last?.id) { previous, latest in
                guard let latest, previous == nil || atBottom || entries.last?.message.role == "user" else { return }
                proxy.scrollTo(latest, anchor: entries.last?.message.role == "agent" ? .top : .bottom)
            }
        }
    }

    @ViewBuilder
    private func bubble(_ entry: Entry) -> some View {
        let message = entry.message
        if message.role == "agent" {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 2) {
                    taskLink(entry.task)
                    if !message.text.isEmpty {
                        WatchReplySpeakButton(message: message, speaker: speaker)
                            .disabled(service.isCapturing || submission != nil)
                    }
                }
                if !message.text.isEmpty { WatchReplyText(text: message.text).equatable() }
                if !message.attachments.isEmpty {
                    Text(LocalizedStringResource("[File attached]", locale: AppLocalization.locale,
                         bundle: AppLocalization.resourceBundle)).font(.caption2).foregroundStyle(.secondary)
                }
                if speaker.usedFallbackVoice(for: message.id) {
                    Text(LocalizedStringResource("thread.speak.fallbackVoice", defaultValue: "Built-in voice",
                         locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8).padding(.bottom, 8)
            .background(Color.gray.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
            .privacySensitive()
        } else {
            VStack(alignment: .trailing, spacing: 4) {
                Text(verbatim: message.text)
                    .font(.caption)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(.white)
                    .padding(8)
                    .background(dimmed ? Color.gray.opacity(0.28) : Color.orange.opacity(0.85),
                                in: RoundedRectangle(cornerRadius: 10))
                    .privacySensitive()
                if message.status == "failed" {
                    taskLink(entry.task, failed: true)
                } else if message.status == "sending" {
                    Text(ThinkingIndicator.label(phase: .answering, backendName: name(entry.task)))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 14)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func name(_ task: ConversationRecord) -> String {
        guard let ref = RemoteAgentRef(rawString: task.backend) else {
            return String(localized: "watch.coordinator.open", defaultValue: "Open task",
                          bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
        return WatchGatewayLabel.visible(for: ref, customs: settings.customGateways)
    }

    private func taskLink(_ task: ConversationRecord, failed: Bool = false) -> some View {
        NavigationLink(value: WatchRoute.thread(task.id)) {
            HStack(spacing: 4) {
                if failed {
                    Text(LocalizedStringResource("watch.coordinator.noReply", defaultValue: "No reply",
                         locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    WatchGatewayBadge(backendRawValue: task.backend)
                }
                Text(verbatim: name(task)).font(.caption2.weight(.semibold))
                    .lineLimit(2).minimumScaleFactor(0.85)
                Image(systemName: "chevron.forward").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 40, alignment: failed ? .trailing : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(LocalizedStringResource("watch.coordinator.open", defaultValue: "Open task",
            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
    }

    // The local suggestion and each action are paired with the exact pending
    // request. The session repeats the comparison under its cross-process lock.
    private func review(_ original: Draft) -> some View {
        let choices = status?.offeredNames ?? []
        return ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                if let status {
                    Text(verbatim: status.title).font(.headline)
                    if let task = status.taskPreview {
                        Text(verbatim: task).font(.caption2).foregroundStyle(.secondary)
                    }
                    if choices.isEmpty {
                        Text(verbatim: status.detail).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(LocalizedStringResource("watch.coordinator.pending", defaultValue: "Waiting for your reply",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)).font(.headline)
                    Text(verbatim: CoordinatorShortcutCard(.ask([]), inline: true).detail)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: original.text).font(.caption).foregroundStyle(.secondary)
                if choices.count <= 3 {
                    choiceButtons(choices, for: original)
                } else {
                    Button(LocalizedStringResource("watch.coordinator.more", defaultValue: "Choose gateway",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) {
                        moreChoices = true
                    }.confirmationDialog("", isPresented: $moreChoices) { choiceButtons(choices, for: original) }
                }
                let cancel = String(localized: "coordinator.voice.cancel", defaultValue: "Cancel",
                                    bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                Button(cancel, role: .cancel) { submit(cancel, matching: original) }
                    .frame(maxWidth: .infinity)
                // This field belongs to the scrolling review. Pinning it to
                // the watch face would put the editor over a send command.
                if !dimmed { composer }
                if let status {
                    switch status.playback {
                    case .normal: EmptyView()
                    case .apple: Text(LocalizedStringResource("coordinator.voice.apple", defaultValue: "Used the Apple voice",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)).font(.caption2)
                    case .silent: Text(LocalizedStringResource("coordinator.voice.silent", defaultValue: "Voice unavailable",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)).font(.caption2)
                    }
                }
            }
            .font(.caption).padding(.horizontal, 4).privacySensitive()
            .controlSize(.small)
            .disabled(resolving || !settings.isWatchEnabled() || shortcut.invocation != nil)
        }
    }

    private func choiceButtons(_ names: [String], for original: Draft) -> some View {
        ForEach(names, id: \.self) { name in
            let command = CoordinatorShortcutCard.send(name)
            Button(command) { submit(command, matching: original) }
                .tint(AppColors.brandAmber)
                .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var composer: some View {
        if !settings.isWatchEnabled() {
            Text(LocalizedStringResource("watch.ask.disabled", defaultValue: "Ask is turned off.",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)).font(.caption)
        } else if case .error = service.state {
            EmptyView()
        } else if resolving || shortcut.invocation != nil {
            HStack {
                ProgressView().controlSize(.small).tint(AppColors.brandAmber)
                Text(LocalizedStringResource("watch.coordinator.finding", defaultValue: "Finding a gateway…",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)).font(.caption2)
            }.frame(minHeight: 40)
        } else if service.isBusy {
            if case .waiting(let started) = service.state, let id = service.inFlightConversationID,
               entries.contains(where: { $0.task.id == id && $0.message.status == "sending" }) {
                Button(LocalizedStringResource("Stop", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) {
                    guard service.inFlightConversationID == id,
                          case .waiting(let active) = service.state, active == started else { return }
                    service.cancelRecording()
                }.font(.caption)
            }
        } else if status == nil || pending != nil {
            let expected = pending
            HStack(spacing: 5) {
                // watchOS presents its native dictation, keyboard or scribble
                // editor. There is deliberately no second recording pipeline.
                let prompt = expected == nil
                    ? LocalizedStringResource("Message", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                    : LocalizedStringResource("watch.coordinator.clarify", defaultValue: "Clarify",
                                              locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                TextField(prompt, text: Binding(get: { draft }, set: {
                    if pending == expected { draft = $0 }
                }))
                    .id(expected?.started)
                    .font(.caption).lineLimit(1).focused($editing)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
                    .clipShape(Capsule())
                if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button { submit(draft, matching: expected) } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 36)).foregroundStyle(AppColors.brandAmber)
                            .frame(width: 40, height: 40).contentShape(Circle())
                    }.buttonStyle(.plain)
                    .accessibilityLabel(Text(LocalizedStringResource("Send message", locale: AppLocalization.locale,
                        bundle: AppLocalization.resourceBundle)))
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 3)
        }
    }

    private func submit(_ text: String, matching expected: Draft?) {
        guard isMain, !resolving, !service.isBusy, settings.isWatchEnabled(), pending == expected,
              shortcut.invocation == nil, !dimmed, scenePhase == .active else { return }
        editing = false
        speaker.stop()
        abandonPresentation()
        status = nil
        submission = Task { @MainActor in
            let presentation = CoordinatorShortcutPresentation()
            // A long spoken prompt must never keep someone who can already
            // read the question waiting for the Send button to appear.
            presentation.showInlineQuestion = { question, original in
                guard !Task.isCancelled else { return }
                pending = original
                status = question
                draft = ""
                presentingQuestion = true
            }
            let card = await presentation.perform(text, showShortcutSheet: false, matching: expected)
            guard !Task.isCancelled else { return }
            if !presentingQuestion && (presentation.sentConversationID != nil || card.isQuestion ||
                                      (presentation.pendingDraft == nil && expected != nil)) {
                draft = ""
            }
            pending = presentation.pendingDraft
            status = presentation.sentConversationID == nil ? card : nil
            presentingQuestion = false
            submission = nil
            syncPending()
            refresh += 1
        }
    }

    private func abandonPresentation() {
        if presentingQuestion && shortcut.invocation == nil { CoordinatorWatchAction.stopSpeaking() }
        submission?.cancel()
        submission = nil
        presentingQuestion = false
    }

    private func syncPending() {
        guard isMain, submission == nil, shortcut.card == nil else { return }
        let store = CoordinatorPendingStore()
        let current: Draft?
        if store.hasFile {
            guard let lease = try? store.acquire() else { return }
            current = try? lease.read()
        } else { current = nil }
        guard current != pending else { return }
        pending = current?.isLive(at: Date()) == true ? current : nil
        status = nil
        draft = ""
    }

    private func expirePending() async {
        guard let original = pending else { return }
        let interval = original.started.timeIntervalSinceNow + Draft.lifetime
        do { try await Task.sleep(for: .seconds(max(0, min(interval, Draft.lifetime)))) }
        catch { return }
        guard pending == original else { return }
        pending = nil
        draft = ""
        status = CoordinatorShortcutCard(.expired)
    }

    private func reload() async {
        do {
            let recent = try await ConversationStore.shared.fetchCoordinatorTimeline(
                id: topicID, newestLimit: limit + 1
            )
            guard !Task.isCancelled else { return }
            var messages: [Entry] = []
            for task in recent.conversations {
                guard let turns = recent.messagesByConversation[task.id] else { continue }
                for turn in turns { messages.append(Entry(task: task, message: turn)) }
            }
            messages.sort { lhs, rhs in
                if lhs.message.createdAt != rhs.message.createdAt {
                    return lhs.message.createdAt < rhs.message.createdAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            entries = Array(messages.suffix(limit))
            hasEarlier = messages.count > limit
            loaded = true
            loadFailed = false
            attemptAutoSpeak()
        } catch {
            if !Task.isCancelled { loadFailed = true }
        }
    }

    /// The mailbox knows the exact reply. Neither a newer reply in a
    /// different task nor the previous answer from this one can substitute.
    private func attemptAutoSpeak() {
        guard ready, pending == nil, status == nil, submission == nil, settings.isWatchEnabled(),
              let shortcutTask, let request = mailbox.pending,
              request.conversationID == shortcutTask, let id = request.messageID,
              let reply = entries.first(where: { $0.task.id == shortcutTask && $0.id == id && $0.message.role == "agent" }),
              settings.readRepliesAloud(), mailbox.consume(matching: shortcutTask) else { return }
        speaker.speak(reply.message.text, messageID: id)
    }
}
