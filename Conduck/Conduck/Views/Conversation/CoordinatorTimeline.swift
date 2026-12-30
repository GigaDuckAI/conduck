// SPDX-License-Identifier: Apache-2.0

// Coordinator displays the original messages from several independent
// conversations. All actions keep the source conversation ID. Reading the
// combined view must never mark an offscreen task as seen, change which
// gateway gets the next request, or restart a delivery.

import SwiftUI

struct CoordinatorTimeline: View {
    let rows: [CoordinatorChat.Row]
    let liveReplyID: UUID?
    let customs: [CustomGateway]
    let hasMore: Bool
    let loadMore: () -> Void
    let onReply: (CoordinatorChat.Row) -> Void
    let onOpenTask: (UUID) -> Void

    @Environment(\.workbenchDestinationIsActive) private var isActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var speaker = ThreadSpeaker(engine: ReplyVoice())
    @State private var atBottom = true
    @State private var unseenReply = false
    @State private var pageAnchor: UUID?
    private static let end = "coordinator.timeline.end"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    if hasMore {
                        Button {
                            pageAnchor = rows.first?.id
                            loadMore()
                        } label: {
                            Text(LocalizedStringResource("coordinator.timeline.earlier", defaultValue: "Show earlier messages", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppColors.brandAmber)
                                .frame(minHeight: 44)
                        }
                        .inlineLinkButton()
                    }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        CoordinatorBubble(
                            row: row, customs: customs, speaker: speaker,
                            showContext: index > 0 && rows[index - 1].conversation.id != row.conversation.id,
                            reply: { onReply(row) },
                            openTask: { onOpenTask(row.conversation.id) }
                        )
                        .id(row.id)
                    }
                    Color.clear.frame(height: 1)
                        .id(Self.end)
                        .onScrollVisibilityChange { visible in
                            if visible { atBottom = true; unseenReply = false }
                        }
                }
                .padding(16)
                .frame(maxWidth: Constants.Layout.chatContentWidth)
                .frame(maxWidth: .infinity)
            }
            .scrollContentBackground(.hidden)
            .dismissesKeyboardOnScrollOrTap()
            .onAppear { proxy.scrollTo(Self.end, anchor: .bottom) }
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting || phase == .decelerating {
                    atBottom = false
                } else if phase == .idle {
                    let geometry = context.geometry
                    atBottom = geometry.visibleRect.maxY >= geometry.contentSize.height - 18
                    if atBottom { unseenReply = false }
                }
            }
            .onChange(of: rows.first?.id) { _, _ in
                guard let anchor = pageAnchor else { return }
                pageAnchor = nil
                proxy.scrollTo(anchor, anchor: .top)
            }
            // Count alone misses a new reply when paging the latest turns.
            .onChange(of: rows.last?.id) { _, _ in
                if atBottom { scrollToEnd(proxy) }
                else if rows.last?.message.role == "agent" { unseenReply = true }
            }
            .onChange(of: rows.last?.message.status) { _, status in
                if atBottom && status == "failed" { proxy.scrollTo(Self.end, anchor: .bottom) }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.containerSize.height - geometry.contentInsets.bottom
            } action: { previous, current in
                if atBottom && current < previous { proxy.scrollTo(Self.end, anchor: .bottom) }
            }
            .overlay(alignment: .bottom) {
                if unseenReply && !atBottom {
                    Button { scrollToEnd(proxy) } label: {
                        Label("New reply below", systemImage: "arrow.down") // xcstrings
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(AppColors.brandAmber, in: Capsule())
                            .foregroundStyle(AppColors.background)
                            .shadow(color: AppColors.shadow.opacity(0.4), radius: 6, y: 3)
                            .frame(minHeight: 44)
                    }
                    .primaryCTAButton()
                    .padding(.bottom, 8)
                }
            }
        }
        .modifier(AppReviewChatActivity(
            active: isActive, atBottom: atBottom, liveReplyID: liveReplyID,
            latest: rows.last?.message, speaker: speaker
        ))
        .appReviewBusy(isActive && (speaker.state != .idle || rows.last?.message.status == "failed"))
        .onChange(of: isActive) { _, active in if !active && speaker.state != .idle { speaker.stop() } }
        .onDisappear { if speaker.state != .idle { speaker.stop() } }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        #if os(macOS)
        // Avoid repeated synchronous Markdown layout on the desktop.
        proxy.scrollTo(Self.end, anchor: .bottom)
        #else
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            proxy.scrollTo(Self.end, anchor: .bottom)
        }
        #endif
    }
}

private struct CoordinatorBubble: View {
    let row: CoordinatorChat.Row
    let customs: [CustomGateway]
    let speaker: ThreadSpeaker
    let showContext: Bool
    let reply: () -> Void
    let openTask: () -> Void

    @Environment(\.workbenchDestinationIsActive) private var isActive
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appearsActive) private var appearsActive
    @State private var copied = false
    @State private var visible = false
    @State private var deliveryVisible = false
    @State private var owner = UUID()

    private var message: MessageRecord { row.message }
    private var user: Bool { message.role == "user" }
    private var ref: RemoteAgentRef? { RemoteAgentRef(rawString: row.conversation.backend) }
    private var gateway: String {
        let fallback = String(localized: "thread.gatewayLock.title", defaultValue: "Gateway", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        guard let ref else { return fallback }
        return ReplySanitizer.displayLine(
            RemoteAgentRefMetadata.displayName(for: ref, customs: customs), maxLength: 80, fallback: fallback
        )
    }
    private var playback: SpeakState { speaker.speakState(for: message.id) }
    private var tint: Color { user ? AppColors.background.opacity(0.75) : AppColors.textTertiary }
    private var linkTitle: LocalizedStringResource {
        LocalizedStringResource("coordinator.timeline.open", defaultValue: "Open task", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }
    private var replyTitle: LocalizedStringResource {
        LocalizedStringResource("coordinator.timeline.reply", defaultValue: "Reply to this task", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    var body: some View {
        VStack(alignment: user ? .trailing : .leading, spacing: 6) {
            HStack(spacing: 0) {
                if user { Spacer(minLength: 48) }
                bubble
                if !user { Spacer(minLength: 48) }
            }
            if user && (message.status == "sending" || message.status == "failed") {
                delivery
                    .onScrollVisibilityChange(threshold: 0.5) { deliveryVisible = $0 }
                    .onDisappear { deliveryVisible = false }
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .task(id: visibleTail) { await markVisibleTail() }
        .onDisappear { ActiveViewTracker.untrack(row.conversation.id, ownerID: owner) }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !user {
                HStack(spacing: 7) {
                    if let ref { GatewayBadge(ref: ref, customs: customs, diameter: 20).accessibilityHidden(true) }
                    Text(verbatim: gateway)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppColors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // A reply can arrive after a question on a different task.
                // Show which job it belongs to without repeating every prompt.
                if showContext {
                    Text(verbatim: row.conversation.displayTitle)
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(AppColors.textSecondary)
                }
            }
            if !message.text.isEmpty {
                if user {
                    Text(verbatim: message.text)
                        .font(.body)
                        .foregroundStyle(AppColors.background)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } else {
                    AgentMarkdownBody(messageID: message.id, text: message.text).equatable()
                }
            }
            if !message.attachments.isEmpty || message.outputDeliveryOutcome?.isSilent == false {
                Button(action: openTask) {
                    Label(LocalizedStringResource("coordinator.timeline.files", defaultValue: "View files in task", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                          systemImage: "paperclip")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(user ? AppColors.background : AppColors.brandAmber)
                        .frame(minHeight: 44)
                }
                .inlineLinkButton()
            }
            if !user && speaker.usedFallbackVoice(for: message.id) {
                Label(LocalizedStringResource("thread.speak.fallbackVoice", defaultValue: "Built-in voice", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                      systemImage: "speaker.wave.1")
                    .font(.caption2)
                    .foregroundStyle(AppColors.textSecondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    metadata.fixedSize()
                    Spacer(minLength: 2)
                    actions
                }
                VStack(alignment: .trailing, spacing: 0) {
                    metadata.frame(maxWidth: .infinity, alignment: .leading)
                    actions
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(user ? AppColors.brandAmber : AppColors.cardBackgroundElevated,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(AppColors.brandAmber.opacity(playback == .idle ? 0 : 0.6), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: 520, alignment: user ? .trailing : .leading)
    }

    private var metadata: some View {
        HStack(spacing: 10) {
            if user { SourceDeviceChip(device: message.sourceDevice) }
            Text(message.createdAt, format: .dateTime.hour().minute())
                .font(.caption2)
                .foregroundStyle(tint)
        }
    }

    private var actions: some View {
        HStack(spacing: 2) {
            if !user {
                MessageActionButton(systemImage: "arrowshape.turn.up.left", tint: tint,
                                    accessibilityLabel: Text(replyTitle), action: reply)
                    .accessibilityValue(Text(verbatim: row.conversation.displayTitle))
                    .help(Text(replyTitle))
                if !message.text.isEmpty { speakButton }
            }
            Menu {
                if message.text.contains(where: { !$0.isWhitespace }) {
                    Button {
                        Pasteboard.copy(message.text)
                        copied = true
                        AccessibilityAnnouncer.announce(LocalizedStringResource("bubble.copy.copied", defaultValue: "Copied", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    } label: {
                        Label(LocalizedStringResource("bubble.actions.copy", defaultValue: "Copy message", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "doc.on.doc")
                    }
                }
                Button(action: openTask) { Label(linkTitle, systemImage: "bubble.left") }
            } label: {
                Image(systemName: copied ? "checkmark" : "ellipsis")
                    .font(.system(size: 16)).foregroundStyle(tint)
                    #if os(iOS)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    #endif
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .menuOrder(.fixed)
            .pointerIconButton()
            .accessibilityLabel(LocalizedStringResource("bubble.actions.menu", defaultValue: "Message actions", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }

    private var speakButton: some View {
        let label: LocalizedStringResource = switch playback {
        case .idle: LocalizedStringResource("bubble.speak.aloud", defaultValue: "Speak aloud", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .loading: LocalizedStringResource("bubble.speak.loading", defaultValue: "Loading", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .playing: LocalizedStringResource("bubble.speak.pause", defaultValue: "Pause", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .paused: LocalizedStringResource("bubble.speak.resume", defaultValue: "Resume", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
        return MessageActionButton(accessibilityLabel: Text(label), action: {
            guard isActive, scenePhase == .active, !SpeechExclusivity.shared.isRecordingActive else { return }
            speaker.speak(message.text, messageID: message.id)
        }) {
            if playback == .loading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: playback == .playing ? "pause.fill" : playback == .paused ? "play.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(tint)
            }
        }
        .help(Text(label))
    }

    private var delivery: some View {
        let active = InFlightTurnRegistry.shared.activeTurn(row.conversation.id)
        let local = active?.userMessageID == message.id ? active : nil
        let phase = LiveTurnPhaseResolver.resolve(liveSince: local?.startedAt, dispatchedAt: local?.dispatchedAt,
                                                  pathIsUnsatisfied: NetworkPathObserver.shared.isPathUnsatisfied)?.phase
        let stale = Date.now.timeIntervalSince(message.createdAt) > ConversationActivityResolver.staleSendingGrace
        let confidence: WorkingConfidence = phase == nil ? (stale ? .stale : .hedged) : .live
        return Button(action: openTask) {
            HStack(spacing: 8) {
                if message.status == "failed" {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(AppColors.error)
                    Text(verbatim: gateway).fontWeight(.semibold)
                    Text(LocalizedStringResource("coordinator.timeline.issue", defaultValue: "No reply. View task details.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                } else {
                    if phase != nil && phase != .waitingForNetwork {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    } else if let ref {
                        GatewayBadge(ref: ref, customs: customs, diameter: 18).accessibilityHidden(true)
                    }
                    if phase != .answering { Text(verbatim: gateway).fontWeight(.semibold) }
                    Text(verbatim: ConversationActivityCopy.working(confidence,
                                                                    gatewayName: gateway, phase: phase ?? .sending))
                }
                Image(systemName: "chevron.right").font(.caption2)
            }
            .font(.callout)
            .foregroundStyle(AppColors.textSecondary)
            .frame(minHeight: 44)
        }
        .inlineLinkButton()
        .accessibilityHint(Text(linkTitle))
    }

    private struct Marker: Equatable {
        let messageID: UUID
        let status: String?
        let attemptID: UUID?
    }

    private var visibleTail: Marker? {
        guard visible, isActive, appearsActive, scenePhase == .active,
              message.status != "failed" || deliveryVisible,
              case .valid(let tail) = TailProjection.read(row.conversation.tailProjection, lastActivityAt: row.conversation.lastActivityAt),
              tail.messageID == message.id, tail.role.rawValue == message.role else { return nil }
        return Marker(messageID: message.id, status: message.status, attemptID: message.deliveryAttemptID)
    }

    // Only the visible tail of each source can retire its attention marks.
    // The iOS list and settings cover their presenter without unmounting it.
    private func markVisibleTail() async {
        let id = row.conversation.id
        ActiveViewTracker.untrack(id, ownerID: owner)
        guard let tail = visibleTail else { return }
        #if os(iOS)
        while !ThreadCoverage.isThreadExposed {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
        #endif
        guard !Task.isCancelled, visible else { return }
        ActiveViewTracker.track(id, ownerID: owner)
        ReadStateStore.shared.markViewedAndAcknowledgeFailure(
            id, lastActivityAt: message.createdAt, attemptID: tail.status == "failed" ? tail.attemptID : nil
        )
        NotificationDeepLink.clearDelivered(for: id)
    }
}
