// SPDX-License-Identifier: Apache-2.0

// Deleting a project is a reviewed choice over an immutable material set.
// Keeping is the default; removing Work materials never removes sent chat
// history or gateway files. A stale review must be reopened, never enlarged.

import SwiftUI

struct WorkDeskProjectDeletionSheet: View {
    let review: WorkDeskProjectDeletionReview
    let organization: WorkDeskOrganization
    let onDeleted: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isDeleting = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(LocalizedStringResource("workdesk.project.delete.question",
                        defaultValue: "Delete “\(review.projectTitle)”?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.title2.weight(.semibold))
                    Text(LocalizedStringResource("workdesk.project.delete.context",
                        defaultValue: "The project and its saved context will be removed.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .foregroundStyle(AppColors.textSecondary)
                    if review.conversationCount > 0 {
                        Text(WorkDeskCopy.retainedConversationCount(review.conversationCount))
                            .foregroundStyle(AppColors.textSecondary)
                    }
                    if !review.sharedMaterialIDs.isEmpty {
                        Text(LocalizedStringResource("workdesk.project.delete.shared",
                            defaultValue: "Some materials also appear on Home or in other projects.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .font(.subheadline).foregroundStyle(AppColors.textSecondary)
                    }
                    if let error {
                        Text(verbatim: error).foregroundStyle(AppColors.warning)
                        Text(LocalizedStringResource("workdesk.project.delete.reopen",
                            defaultValue: "Close this review and choose Delete project again to review the latest materials.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .font(.subheadline).foregroundStyle(AppColors.textSecondary)
                    } else if review.materialCount > 0 {
                        Text(WorkDeskCopy.materialCount(review.materialCount))
                            .font(.headline)
                        VStack(alignment: .leading, spacing: 8) {
                            Button {
                                delete(keepingMaterials: true)
                            } label: {
                                actionLabel(LocalizedStringResource("workdesk.project.delete.keep",
                                    defaultValue: "Delete project only", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("workdesk-delete-project-keep")
                            Text(LocalizedStringResource("workdesk.project.delete.keep.homeExplanation",
                                defaultValue: "Materials only in this project return to Home. Others stay where they are. Notes stay attached.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                                .font(.subheadline).foregroundStyle(AppColors.textSecondary)
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Button(role: .destructive) {
                                delete(keepingMaterials: false)
                            } label: {
                                actionLabel(LocalizedStringResource("workdesk.project.delete.materialsEverywhere",
                                    defaultValue: "Delete project and materials everywhere", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("workdesk-delete-project-materials")
                            Text(LocalizedStringResource("workdesk.project.delete.remove.explanation",
                                defaultValue: "Deletes these materials and notes from Work on all synced devices. Chats and files sent to gateways remain.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                                .font(.subheadline).foregroundStyle(AppColors.textSecondary)
                        }
                    } else {
                        Button(WorkDeskCopy.deleteProjectAndMaterials(0), role: .destructive) {
                            delete(keepingMaterials: true)
                        }.buttonStyle(.bordered)
                    }
                    if isDeleting { ProgressView() }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(isDeleting)
            }
            .navigationTitle(Text(LocalizedStringResource("workdesk.project.delete.review", defaultValue: "Delete project", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedStringResource("common.cancel", defaultValue: "Cancel", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) { dismiss() }
                        .disabled(isDeleting)
                }
            }
        }
        .workboardDesktopSheetFrame(minWidth: 320, minHeight: 400, idealWidth: 480)
        .presentationDetents([.large])
        .interactiveDismissDisabled(isDeleting)
    }

    // Both actions delete the project. Let the full scope wrap, especially
    // the final word of the destructive action on narrow screens.
    private func actionLabel(_ title: LocalizedStringResource) -> some View {
        Text(title)
            .lineLimit(nil)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            #if os(iOS)
            .frame(maxWidth: .infinity, minHeight: WorkboardMetrics.touchTarget)
            #endif
    }

    private func delete(keepingMaterials: Bool) {
        guard !isDeleting, error == nil else { return }
        isDeleting = true
        Task {
            let saved = await organization.deleteProject(review: review, deleteMaterials: !keepingMaterials)
            isDeleting = false
            if saved { onDeleted(keepingMaterials); dismiss() }
            else {
                error = organization.errorMessage
                    ?? String(localized: "workdesk.project.delete.failed", defaultValue: "The project couldn’t be deleted.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                organization.errorMessage = nil
            }
        }
    }
}
