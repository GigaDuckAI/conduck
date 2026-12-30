// SPDX-License-Identifier: Apache-2.0

// Manual review groups continuations separately from new requests. A check
// mark never moves to a different task when two jobs use the same gateway.

import SwiftUI

struct CoordinatorReviewSheet: View {
    let review: CoordinatorReview
    let rows: [CoordinatorChat.Row]
    let onSend: (CoordinatorReview.Target) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var customs: [CustomGateway] = []
    @State private var expanded = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    draftPreview
                    switch review.phase {
                    case .idle, .loading:
                        HStack(spacing: 12) {
                            ProgressView().controlSize(.small)
                            Text(LocalizedStringResource("coordinator.chat.finding", defaultValue: "Finding a gateway with OpenRouter…", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        }
                        .foregroundStyle(AppColors.textSecondary)
                    case .setup(let issue):
                        notice(issue.setupDescription)
                    case .stale:
                        notice(LocalizedStringResource("coordinator.chat.stale", defaultValue: "Your gateways changed. Close this sheet and check the draft again.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    case .rejected:
                        notice(LocalizedStringResource("coordinator.chat.rejected", defaultValue: "Couldn’t start the chat. Close this sheet and check the selected gateway.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    case .manual(let failure):
                        if let failure { notice(manualReason(failure)) }
                        gatewayList
                    case .ready, .checking, .submitting:
                        gatewayList
                    case .closed:
                        EmptyView()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(AppColors.background)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let chosen = review.selected, let target = review.selection, review.phase == .ready || review.busy {
                    sendButton(chosen, target: target)
                }
            }
            .navigationTitle(Text(LocalizedStringResource("coordinator.chat.where", defaultValue: "Where should this go?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedStringResource("coordinator.chat.close", defaultValue: "Close", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) {
                        dismiss()
                    }
                    .disabled(review.busy)
                }
            }
        }
        .foregroundStyle(AppColors.textPrimary)
        .tint(AppColors.brandAmber)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(review.busy)
        #if os(macOS)
        .frame(width: 490, height: 520)
        #else
        // Keep the alternative gateways visible above the pinned send
        // button on compact phones, and allow expansion for longer drafts.
        .presentationDetents([.fraction(0.82), .large])
        .presentationDragIndicator(.visible)
        #endif
        .task {
            if review.text.count > 72 || review.text.contains("\n") { expanded = true }
            customs = await SettingsManager.shared.customGateways()
        }
    }

    private var draftPreview: some View {
        let collapsible = review.text.count > 72 || review.text.contains("\n")
        return VStack(alignment: .leading, spacing: 8) {
            Text(LocalizedStringResource("coordinator.chat.draft", defaultValue: "Your message", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppColors.textTertiary)
            Text(verbatim: review.text)
                .lineLimit(collapsible && !expanded ? 4 : nil)
                .fixedSize(horizontal: false, vertical: true)
            if collapsible {
                Button {
                    expanded.toggle()
                } label: {
                    Text(expanded
                         ? LocalizedStringResource("coordinator.chat.less", defaultValue: "Show less", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                         : LocalizedStringResource("coordinator.chat.more", defaultValue: "Show full message", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(AppColors.brandAmber)
                }
                .inlineLinkButton()
            }
        }
    }

    private func notice(_ message: LocalizedStringResource) -> some View {
        Label {
            Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "info.circle").foregroundStyle(AppColors.brandAmber)
        }
        .foregroundStyle(AppColors.textSecondary)
    }

    private func manualReason(_ failure: CoordinatorClientError) -> LocalizedStringResource {
        switch failure {
        case .unauthorized:
            LocalizedStringResource("coordinator.chat.auth", defaultValue: "Check your OpenRouter key in Personal AI. You can still choose a gateway.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .invalidInput:
            LocalizedStringResource("coordinator.chat.input", defaultValue: "Couldn’t check this message. Choose a gateway or shorten your draft.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .unavailable, .invalidResponse:
            LocalizedStringResource("coordinator.chat.unavailable", defaultValue: "Coordinator is unavailable. Choose a gateway or try again later.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }

    private var gatewayList: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let suggestion = review.suggested, suggestion.task == nil {
                newTasks
                continuations
            } else {
                continuations
                newTasks
            }
        }
        .disabled(review.busy)
    }

    // Only the original suggestion can influence order. A tap never
    // moves a row out from under the user.
    @ViewBuilder private var continuations: some View {
        if !review.tasks.isEmpty {
            heading(LocalizedStringResource("coordinator.chat.resume", defaultValue: "Continue a task", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            let tasks = review.tasks.sorted { $0.ref == review.suggested?.task && $1.ref != review.suggested?.task }
            ForEach(tasks, id: \.ref) { task in
                if let owner = review.choices.first(where: { $0.ref.rawString == task.backend }) {
                    choice(owner, task: task)
                }
            }
        }
    }

    @ViewBuilder private var newTasks: some View {
        heading(LocalizedStringResource("coordinator.chat.fresh", defaultValue: "Start a new task", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        let choices = review.choices.sorted { $0.ref == review.suggested?.ref && $1.ref != review.suggested?.ref }
        ForEach(choices) { candidate in
            choice(candidate, task: nil)
        }
    }

    private func heading(_ title: LocalizedStringResource) -> some View {
        Text(title).font(.subheadline.weight(.semibold))
            .foregroundStyle(AppColors.textSecondary)
            .padding(.top, 6)
    }

    private func choice(_ candidate: CoordinatorCandidate, task: CoordinatorTask?) -> some View {
        let target = CoordinatorReview.Target(ref: candidate.ref, task: task?.ref)
        let picked = review.selection == target
        let suggested = review.suggested == target
        return Button {
            review.choose(target)
        } label: {
            HStack(spacing: 12) {
                GatewayBadge(ref: candidate.ref, customs: customs, diameter: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    if suggested {
                        Text(LocalizedStringResource("coordinator.chat.suggested", defaultValue: "Suggested", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppColors.brandAmber)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: candidate.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(AppColors.textPrimary)
                        if let task, let row = rows.first(where: { $0.id == task.ref.tailID }) {
                            Text(row.message.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                                .font(.caption2).foregroundStyle(AppColors.textTertiary)
                        }
                    }
                    Text(verbatim: task?.opening ?? candidate.profile.summary)
                        .font(.caption)
                        .foregroundStyle(AppColors.textSecondary)
                        .lineLimit(3)
                    if let task, review.tasks.contains(where: {
                        $0.ref != task.ref && $0.backend == task.backend && $0.opening == task.opening
                    }), let row = rows.first(where: { $0.id == task.ref.tailID }) {
                        Text(verbatim: ReplySanitizer.displayLine(row.message.text, maxLength: 100, fallback: "…"))
                            .font(.caption).foregroundStyle(AppColors.textSecondary).italic().lineLimit(2)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(picked ? AppColors.brandAmber : AppColors.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(picked ? AppColors.brandAmber.opacity(0.09) : AppColors.cardBackground,
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(picked ? AppColors.brandAmber.opacity(0.6) : AppColors.borderSubtle))
            .contentShape(Rectangle())
        }
        .choiceCardButton(cornerRadius: 14)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    static func sendTitle(_ name: String, followUp: Bool) -> String {
        let phrase = followUp
            ? LocalizedStringResource("coordinator.chat.replyTo", defaultValue: "Reply to %@", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("coordinator.chat.send", defaultValue: "Send to %@", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        return String(format: String(localized: phrase), name)
    }

    private func sendButton(_ chosen: CoordinatorCandidate, target: CoordinatorReview.Target) -> some View {
        Button {
            Task { await onSend(target) }
        } label: {
            HStack(spacing: 8) {
                if review.busy { ProgressView().controlSize(.small).tint(.black) }
                else { Image(systemName: "arrow.up") }
                Text(verbatim: Self.sendTitle(chosen.name, followUp: target.task != nil))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.headline)
            .foregroundStyle(.black)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(AppColors.brandAmber, in: Capsule())
        }
        .primaryCTAButton()
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(review.busy)
        .accessibilityIdentifier("coordinator.send")
        .accessibilityValue(Text(verbatim: review.selectedTask?.opening ?? ""))
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }
}

extension CoordinatorProfile {
    @MainActor var summary: String {
        let tasks = CoordinatorCapability.allCases.filter { capabilities.contains($0) }
            .map { String(localized: $0.title) }
        return notes.isEmpty ? tasks.joined(separator: " · ") : notes
    }
}
