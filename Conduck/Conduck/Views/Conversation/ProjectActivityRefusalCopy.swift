// SPDX-License-Identifier: Apache-2.0

// Conduck
// ProjectActivityRefusalCopy.swift
//
// Chats and VoiceOver explain how to restore an archived project in Work.
// Use the same error text before a send and after a concurrent archive.

import Foundation

enum ProjectActivityRefusalCopy: Equatable {
    case projectArchived

    init(_ refusal: WorkProjectAccessError) {
        switch refusal {
        case .archived: self = .projectArchived
        }
    }

    var sentence: String {
        WorkDeskStoreError.projectArchived.localizedDescription
    }

    /// VoiceOver announces the ACTION the Work button performs.
    var accessibilityLabel: String {
        String(localized: "composer.locked.project.archived.a11yLabel",
               defaultValue: "Open this project in Work", bundle: AppLocalization.bundle, locale: AppLocalization.locale)  // xcstrings: chat-ui
    }

    var accessibilityHint: String {
        String(localized: "composer.locked.project.archived.a11yHint",
               defaultValue: "This project is archived. Restore it in Work to send messages.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)  // xcstrings: chat-ui
    }

    var accessibilityIdentifier: String {
        "composer.locked.projectArchived"
    }
}
