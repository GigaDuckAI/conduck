// SPDX-License-Identifier: Apache-2.0

// Deleting conversations and clearing usage have different scopes when sync is off.

import Foundation

nonisolated enum ContentSyncPresentationPolicy {
    static var toggleLabel: LocalizedStringResource { LocalizedStringResource(
        "settings.contentSync.label", defaultValue: "Sync content with iCloud", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle) }

    static func explanation(enabled: Bool) -> LocalizedStringResource {
        enabled
            ? LocalizedStringResource("settings.contentSync.explanation.on", defaultValue: "Includes chats, eligible files and usage history on all your devices. Settings and keys sync separately.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("settings.contentSync.explanation.off", defaultValue: "Each device stops syncing content when it gets this change. Copies stay on your devices and in iCloud. Settings and keys sync separately.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    static func confirmation(enabling: Bool) -> LocalizedStringResource {
        enabling
            ? LocalizedStringResource("settings.contentSync.enable.message", defaultValue: "New content, edits and deletions made on any of your devices while sync was off will sync with the current iCloud account. Existing iCloud content will appear again.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("settings.contentSync.disable.message", defaultValue: "Each device stops syncing chats, files and usage history when it gets this change. Copies stay on your devices and in iCloud. This won’t free up iCloud storage.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    static func deleteAllConversations(enabled: Bool) -> LocalizedStringResource {
        enabled
            ? LocalizedStringResource("conversations.deleteAll.synced.message", defaultValue: "This removes every conversation and its usage records from this device and all your other devices. This cannot be undone.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("conversations.deleteAll.local.message", defaultValue: "This removes every conversation from this device. These deletions can sync while turning off is still in progress or if you turn content sync back on. Usage history is cleared across all your devices even while content sync is off. This cannot be undone.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }
}
