// SPDX-License-Identifier: Apache-2.0

// Conduck
// CarPlayProjectRefusalCopy.swift
//
// A project can be archived before the driver opens a thread or during
// capture. Give the same spoken guidance on preflight and append failure.
// Only Work on the phone can restore the project, so never suggest a retry
// at the wheel.

import Foundation

enum CarPlayProjectRefusalCopy {
    static func phrase(_ refusal: WorkProjectAccessError) -> String {
        switch refusal {
        case .archived:
            String(localized: "carplay.project.archived.speak",
                   defaultValue: "This project is archived. Restore it in Work on your iPhone to continue.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)  // xcstrings
        }
    }

    /// The spoken line for a send-path throw, or nil for anything that is not
    /// a project refusal — the caller then falls through to its ordinary
    /// error mapping.
    static func phrase(for error: Error) -> String? {
        if let refusal = error as? WorkProjectAccessError { return phrase(refusal) }
        switch error as? WorkDeskStoreError {
        case .projectArchived: return phrase(.archived)
        default: return nil
        }
    }
}
