// SPDX-License-Identifier: Apache-2.0

// A Chat detail surface, sharing navigation and Work controls with ordinary
// conversations. Suggestions stay next to the editable draft. The full chooser
// only appears for a question or when the user asks to change the destination.

import SwiftUI

struct CoordinatorChatView: View {
    let navigation: CoordinatorNavigation
    let onOpenTask: (UUID) -> Void

    var body: some View {
        if let chat = navigation.chat {
            CoordinatorDetail(chat: chat, navigation: navigation, onOpenTask: onOpenTask)
                .id(chat.id)
        }
    }
}

private struct CoordinatorDetail: View {
    @Bindable var chat: CoordinatorChat
    let navigation: CoordinatorNavigation
    let onOpenTask: (UUID) -> Void
    @Environment(\.workbenchDestinationIsActive) private var isActive
    @Environment(\.workDeskConversationResolver) private var resolver
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.scenePhase) private var scenePhase
    @State private var pose = MascotShuffleBag.next()
    @State private var refreshID = 0

    private var visibleTask: UUID? {
        guard isActive, appearsActive, scenePhase == .active else { return nil }
        return chat.sendingVM?.conversationID
    }

    var body: some View {
        VStack(spacing: 0) {
            if chat.id != ConversationRecord.coordinatorHomeID {
                topicTitle
            }
            if chat.loadFailed {
                Button { refreshID += 1 } label: {
                    Label(LocalizedStringResource("coordinator.chat.reload", defaultValue: "Couldn’t load this chat. Try again", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "arrow.clockwise")
                        .foregroundStyle(AppColors.brandAmber).padding(10)
                }
                .inlineLinkButton()
            }
            if !chat.rows.isEmpty {
                CoordinatorTimeline(
                    rows: chat.rows, liveReplyID: chat.sendingVM?.foregroundReplyID,
                    customs: navigation.customs, hasMore: chat.hasMore,
                    loadMore: { Task { await chat.reload(more: true) } },
                    onReply: { row in chat.reply(to: row) },
                    onOpenTask: { if !chat.locked { onOpenTask($0) } }
                )
            } else if chat.loaded {
                emptyChat
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) { input }
        // Setup errors and the routing decision replace the composer.
        .appReviewBusy(isActive && (navigation.issue != nil || chat.lockedForSend || chat.showsChoices))
        .sheet(isPresented: $chat.showsChoices, onDismiss: {
            if case .manual = chat.review?.phase { chat.dismissReview() }
        }) {
            if let review = chat.review {
                CoordinatorReviewSheet(review: review, rows: chat.rows) { target in
                    await chat.confirm(target, for: review, resolver: resolver)
                }
            }
        }
        .onAppear { if isActive { chat.resume() } }
        .onDisappear {
            if let visibleTask { resolver.reportVisible(visibleTask, false) }
            chat.suspend()
        }
        .onChange(of: isActive) { _, active in
            if active { chat.resume(); refreshID += 1 } else { chat.suspend() }
        }
        .onChange(of: visibleTask, initial: true) { previous, current in
            if let previous { resolver.reportVisible(previous, false) }
            if let current { resolver.reportVisible(current, true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .conversationsDidChange)) { _ in refreshID += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .conversationsNeedLocalRefresh)) { _ in refreshID += 1 }
        .task(id: refreshID) {
            guard isActive else { return }
            if chat.loaded { try? await Task.sleep(for: .milliseconds(65)) }
            guard !Task.isCancelled else { return }
            await chat.reload()
            if !Task.isCancelled { await navigation.refreshTopics() }
        }
    }

    private var topicTitle: some View {
        let title = navigation.topics.first { $0.coordinatorID == chat.id }?.displayTitle
        return Text(verbatim: title ?? String(localized: "coordinator.chat.new", defaultValue: "New Coordinator chat", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            .lineLimit(1).font(.subheadline.weight(.medium)).foregroundStyle(AppColors.textSecondary)
            .padding(.horizontal, 24).padding(.vertical, 6)
    }

    private var emptyChat: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 16) {
                EmptyStateMascot(pose: pose, height: 150)
                invitation
            }
            invitation
            Color.clear
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dismissesKeyboardOnEmptySpaceInteraction()
    }

    private var invitation: some View {
        VStack(spacing: 7) {
            Text(LocalizedStringResource("coordinator.chat.welcome", defaultValue: "What do you need?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.title3.weight(.semibold))
                .foregroundStyle(AppColors.textPrimary)
            Text(navigation.automatic
                ? LocalizedStringResource("coordinator.chat.autoIntro", defaultValue: "Coordinator routes your message and asks when the choice is unclear.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                : LocalizedStringResource("coordinator.chat.reviewIntro", defaultValue: "Coordinator suggests a gateway. You decide where to send.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.callout)
                .foregroundStyle(AppColors.textSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 340)
    }

    private var input: some View {
        VStack(spacing: 0) {
            if let issue = navigation.issue {
                Text(issue.setupDescription)
                    .font(.callout).foregroundStyle(AppColors.textSecondary).padding()
            } else {
                if let review = chat.review, review.phase == .ready,
                   let chosen = review.selected, let target = review.selection {
                    confirmation(review, target: target, chosen: chosen)
                        .disabled(!isActive || chat.showsChoices)
                } else {
                    accessories
                        .frame(maxWidth: Constants.Layout.chatContentWidth)
                    CoordinatorComposer(draft: $chat.draft, recorder: chat.recorder, isBusy: chat.lockedForSend) {
                        Task { await chat.submit(resolver: resolver) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var accessories: some View {
        if let review = chat.review {
            switch review.phase {
            case .idle, .loading, .checking, .submitting:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(review.busy
                        ? LocalizedStringResource("coordinator.chat.sending", defaultValue: "Sending…", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                        : LocalizedStringResource("coordinator.chat.finding", defaultValue: "Finding a gateway…", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.subheadline).foregroundStyle(AppColors.textSecondary)
                    Spacer()
                    if !review.busy { close { chat.dismissReview() } }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
            case .ready: EmptyView()
            case .manual:
                Button { chat.showsChoices = true } label: {
                    Label(LocalizedStringResource("coordinator.chat.choose", defaultValue: "Choose a destination", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "arrow.triangle.branch")
                        .frame(minHeight: 44).foregroundStyle(AppColors.brandAmber)
                }
                .inlineLinkButton()
            case .setup(let issue): errorNotice(issue.setupDescription)
            case .stale:
                errorNotice(LocalizedStringResource("coordinator.chat.changed", defaultValue: "The task or gateway changed. Check your message and try again.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            case .rejected:
                errorNotice(LocalizedStringResource("coordinator.chat.notAccepted", defaultValue: "Couldn’t send. Check the task and gateway before trying again.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            case .closed: EmptyView()
            }
        } else if chat.replyUnavailable {
            errorNotice(LocalizedStringResource("coordinator.chat.wait", defaultValue: "Open this task to check its latest reply.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        } else if let task = chat.replyingTo, let ref = RemoteAgentRef(rawString: task.backend) {
            HStack(spacing: 10) {
                Image(systemName: "arrowshape.turn.up.left.fill").foregroundStyle(AppColors.brandAmber)
                recipient(ref, subtitle: task.opening)
                Spacer(minLength: 4)
                close { chat.unpin() }
            }
            .padding(.horizontal, 16)
            .accessibilityIdentifier("coordinator.replying")
        }
    }

    private func recipient(_ ref: RemoteAgentRef, subtitle: String, name: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: name ?? navigation.names[ref.rawString] ?? RemoteAgentRefMetadata.displayName(for: ref, customs: navigation.customs))
                .font(.subheadline.weight(.semibold)).foregroundStyle(AppColors.textPrimary)
            Text(verbatim: subtitle).font(.caption).foregroundStyle(AppColors.textSecondary)
        }
        .multilineTextAlignment(.leading).lineLimit(1)
    }

    private func confirmation(_ review: CoordinatorReview, target: CoordinatorReview.Target,
                              chosen: CoordinatorCandidate) -> some View {
        let detail = review.selectedTask?.opening ?? String(localized: "coordinator.chat.newTask", defaultValue: "New task", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: review.text)
                        .font(.body)
                        .foregroundStyle(AppColors.textPrimary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                    if review.text.count > 72 || review.text.contains("\n") {
                        Button {
                            chat.showsChoices = true
                        } label: {
                            Text(LocalizedStringResource("coordinator.chat.more", defaultValue: "Show full message", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                                .font(.callout.weight(.medium))
                                .foregroundStyle(AppColors.brandAmber)
                        }
                        .inlineLinkButton()
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                close { chat.dismissReview() }
                    .keyboardShortcut(.cancelAction)
                    .help(Text(LocalizedStringResource("coordinator.chat.edit", defaultValue: "Back to draft", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
                    .accessibilityLabel(Text(LocalizedStringResource("coordinator.chat.edit", defaultValue: "Back to draft", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
            }
            Divider()
            HStack(spacing: 10) {
                Button { chat.showsChoices = true } label: {
                    HStack(spacing: 9) {
                        GatewayBadge(ref: chosen.ref, customs: navigation.customs, diameter: 30)
                        recipient(chosen.ref, subtitle: detail, name: chosen.name)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(AppColors.textSecondary)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .choiceCardButton()
                .help(Text(LocalizedStringResource("coordinator.chat.choose", defaultValue: "Choose a destination", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
                .accessibilityHint(Text(LocalizedStringResource("coordinator.chat.choose", defaultValue: "Choose a destination", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
                Button {
                    guard isActive, !chat.showsChoices else { return }
                    Task { await chat.confirm(target, for: review, resolver: resolver) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: target.task == nil ? "arrow.up" : "arrowshape.turn.up.left.fill")
                        Text(target.task == nil
                            ? LocalizedStringResource("composer.send", defaultValue: "Send", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                            : LocalizedStringResource("coordinator.chat.reply", defaultValue: "Reply", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).frame(minHeight: 44)
                    .foregroundStyle(.black).background(AppColors.brandAmber, in: Capsule())
                }
                .primaryCTAButton()
                .accessibilityLabel(Text(verbatim: CoordinatorReviewSheet.sendTitle(chosen.name, followUp: target.task != nil)))
                .accessibilityIdentifier("coordinator.send")
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .background(AppColors.cardBackgroundElevated, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(AppColors.borderSubtle))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: Constants.Layout.chatContentWidth)
    }

    private func close(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.title3).foregroundStyle(AppColors.textTertiary)
                .frame(width: 44, height: 44)
        }
        .pointerIconButton(shape: .circle)
        .accessibilityLabel(Text(LocalizedStringResource("coordinator.chat.close", defaultValue: "Close", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
    }

    private func errorNotice(_ text: LocalizedStringResource) -> some View {
        HStack(spacing: 10) {
            Text(text).font(.callout).foregroundStyle(AppColors.textSecondary)
            Spacer()
            // Dismissing a failed send must leave an explicit reply pinned.
            // Only the separate close on the target itself removes that pin.
            close {
                if chat.replyUnavailable { chat.unpin() }
                else { chat.dismissReview() }
            }
        }
        .padding(.horizontal, 16)
    }
}
