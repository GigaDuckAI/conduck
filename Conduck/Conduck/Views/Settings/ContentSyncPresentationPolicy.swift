// SPDX-License-Identifier: Apache-2.0

// Copy shared by General, destructive actions and unavailable Work files. These
// functions take the requested preference explicitly: OFF must not promise that
// missing bytes will arrive, and a synced usage-clear remains account-wide.

import Foundation

nonisolated enum ContentSyncPresentationPolicy {
    static var toggleLabel: LocalizedStringResource { LocalizedStringResource(
        "settings.contentSync.label", defaultValue: "Sync content with iCloud", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle) }

    static func explanation(enabled: Bool) -> LocalizedStringResource {
        enabled
            ? LocalizedStringResource("settings.contentSync.explanation.on", defaultValue: "Includes chats, Work, eligible files and usage history on all your devices. Settings and keys sync separately.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("settings.contentSync.explanation.off", defaultValue: "Each device stops syncing content when it gets this change. Copies stay on your devices and in iCloud. Settings and keys sync separately.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    static func confirmation(enabling: Bool) -> LocalizedStringResource {
        enabling
            ? LocalizedStringResource("settings.contentSync.enable.message", defaultValue: "New content, edits and deletions made on any of your devices while sync was off will sync with the current iCloud account. Existing iCloud content will appear again.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("settings.contentSync.disable.message", defaultValue: "Each device stops syncing chats, Work, files and usage history when it gets this change. Copies stay on your devices and in iCloud. This won’t free up iCloud storage.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    static func missingFileSummary(enabled: Bool) -> LocalizedStringResource {
        enabled
            ? LocalizedStringResource("workboard.material.syncPending", defaultValue: "Waiting for iCloud…", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("workboard.material.syncOff", defaultValue: "Not on this device · content sync is off", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    static func missingFileExplanation(enabled: Bool, sharing: Bool) -> LocalizedStringResource {
        if !enabled {
            return LocalizedStringResource("workboard.material.syncOff.explanation", defaultValue: "This material is not on this device, and content sync is off. Use a device where the file is available, or turn content sync on in Settings → General.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
        return sharing
            ? LocalizedStringResource("workboard.material.share.syncPending", defaultValue: "This material is still arriving from iCloud. It can be shared once it lands on this device.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("workboard.material.preview.syncPending", defaultValue: "This material is still arriving from iCloud. It will open once it lands on this device.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    static func deleteAllConversations(enabled: Bool) -> LocalizedStringResource {
        enabled
            ? LocalizedStringResource("conversations.deleteAll.synced.message", defaultValue: "This removes every conversation and its usage records from this device and all your other devices. Your Work desk and everything on it stay untouched. This cannot be undone.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("conversations.deleteAll.local.message", defaultValue: "This removes every conversation from this device. These deletions can sync while turning off is still in progress or if you turn content sync back on. Usage history is cleared across all your devices even while content sync is off. Your Work desk stays untouched. This cannot be undone.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }
}
