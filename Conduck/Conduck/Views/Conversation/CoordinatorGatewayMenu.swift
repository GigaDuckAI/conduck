// SPDX-License-Identifier: Apache-2.0

// Same Chat menu on all three hosts. Opening a destination never hands it
// another conversation's contents. Clone & continue remains a distinct action.

import SwiftUI

struct CoordinatorGatewayMenu: View {
    let navigation: CoordinatorNavigation
    let options: [GatewayPicker.Option]
    let selectedRef: RemoteAgentRef?
    let onOpen: (UUID) -> Void
    let onDirect: (RemoteAgentRef) -> Void
    let onClone: (() -> Void)?
    var directTitle: String?

    private var title: String {
        if navigation.isOpen {
            return String(localized: "coordinator.settings.title", defaultValue: "Coordinator", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
        return directTitle ?? options.first { $0.ref == selectedRef }?.name ?? String(localized:
            "workdesk.conversation.gateway.choose", defaultValue: "Choose a gateway", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }

    var body: some View {
        Menu {
            let main = ConversationRecord.coordinatorHomeID
            Button { onOpen(main) } label: {
                Label {
                    Text(navigation.isOpen
                        ? LocalizedStringResource("coordinator.chat.main", defaultValue: "Main chat", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                        : LocalizedStringResource("coordinator.settings.title", defaultValue: "Coordinator", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                } icon: {
                    Image(systemName: navigation.selectedID == main ? "checkmark" : "arrow.triangle.branch")
                }
            }
            .disabled(!navigation.available)
            .accessibilityIdentifier("coordinator.home")
            if navigation.isOpen, navigation.available {
                Button { onOpen(UUID()) } label: {
                    Label(LocalizedStringResource("coordinator.chat.new", defaultValue: "New Coordinator chat", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "square.and.pencil")
                }
                if !navigation.topics.isEmpty || !navigation.unfinishedTopics.isEmpty {
                    Menu {
                        ForEach(navigation.unfinishedTopics, id: \.self) { id in
                            if let draft = navigation.drafts[id]?.draft {
                                Button { onOpen(id) } label: {
                                    Label(ReplySanitizer.displayLine(draft, maxLength: 48, fallback: "…"), systemImage: "pencil")
                                }
                            }
                        }
                        ForEach(navigation.topics) { topic in
                            if let group = topic.coordinatorID {
                                Button { onOpen(group) } label: {
                                    if group == navigation.selectedID {
                                        Label(topic.displayTitle, systemImage: "checkmark")
                                    } else {
                                        Text(verbatim: topic.displayTitle)
                                    }
                                }
                            }
                        }
                    } label: {
                        Label(LocalizedStringResource("coordinator.chat.topics", defaultValue: "Other chats", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "bubble.left.and.bubble.right")
                    }
                }
            }
            Section {
                ForEach(options) { option in
                    let selected = !navigation.isOpen && option.ref == selectedRef
                    Button { if !selected { onDirect(option.ref) } } label: {
                        if selected { Label(option.name, systemImage: "checkmark") }
                        else { Text(verbatim: option.name) }
                    }
                    .accessibilityIdentifier("gateway-option-" + option.id)
                }
            } header: {
                Text(LocalizedStringResource("coordinator.chat.direct", defaultValue: "Direct chat", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
            if let onClone, !navigation.isOpen {
                Divider()
                Button(action: onClone) {
                    Label(LocalizedStringResource("conversations.switchGateway", defaultValue: "Clone & continue on another gateway", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "square.on.square")
                }
            }
        } label: {
            HStack(spacing: 5) {
                if navigation.isOpen {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppColors.brandAmber)
                }
                #if os(iOS)
                if !navigation.isOpen {
                    GatewayPresenceDot(ref: selectedRef, standaloneAccessibility: false)
                }
                #endif
                Text(verbatim: title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    #if os(macOS)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppColors.textSecondary)
                    .frame(maxWidth: 196)
                    #else
                    .font(.headline)
                    .foregroundStyle(AppColors.textPrimary)
                    #endif
                Image(systemName: "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(AppColors.textSecondary)
            }
            #if os(macOS)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(AppColors.cardBackgroundElevated, in: Capsule())
            #endif
        }
        .menuOrder(.fixed)
        #if os(macOS)
        .menuStyle(.button)
        .pointerIconButton(shape: .capsule)
        .help(String(localized: LocalizedStringResource("chat.chooseAI.label", defaultValue: "Choose AI", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
        #else
        .gatewayPresenceAccessibilityValue(for: navigation.isOpen ? nil : selectedRef)
        #endif
        .accessibilityIdentifier("toolbar.gatewayPicker")
        .accessibilityLabel(Text(verbatim: title))
    }
}
