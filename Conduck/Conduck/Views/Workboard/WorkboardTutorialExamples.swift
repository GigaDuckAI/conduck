// SPDX-License-Identifier: Apache-2.0

// WorkboardTutorialExamples.swift
// Conduck
//
// Each example occupies the same space as the introductory illustration.
// Keep the passive cues centered and allow taller cards for text wrapping.

import SwiftUI
#if os(macOS)
import KeyboardShortcuts
#endif

private struct WorkboardTourCue<Copy: View>: View {
    let symbol: String
    let tint: Color
    @ViewBuilder let copy: () -> Copy

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(spacing: 7) { copy() }
                .onboardingScaledFont(.title3, weight: .semibold)
                .foregroundStyle(AppColors.textPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onboardingCardPadding()
        .frame(maxWidth: 360, minHeight: 160)
        .glassCardBackground()
        .accessibilityElement(children: .combine)
    }
}

struct WorkboardTourCaptureCue: View {
    var body: some View {
        WorkboardTourCue(symbol: captureSymbol, tint: AppColors.brandAmber) {
            #if os(macOS)
            Text(LocalizedStringResource(
                "workdesk.tour.capture.mac.action", defaultValue: "Capture to Work…"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            if let shortcut = KeyboardShortcuts.getShortcut(for: .captureToWork) {
                Text(verbatim: shortcut.description)
                    .onboardingScaledFont(.subheadline)
                    .foregroundStyle(AppColors.textSecondary)
            }
            #else
            Text(LocalizedStringResource(
                "workdesk.tour.example.add", defaultValue: "Add to Work"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            #endif
        }
    }

    private var captureSymbol: String {
        #if os(macOS)
        "menubar.rectangle"
        #else
        "square.and.arrow.up"
        #endif
    }
}

struct WorkboardTourProjectCue: View {
    var body: some View {
        WorkboardTourCue(symbol: "folder.fill", tint: AppColors.brandTeal) {
            Text(LocalizedStringResource(
                "workdesk.tour.example.project", defaultValue: "Website refresh"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            WorkboardTourMaterialCount()
        }
    }
}

struct WorkboardTourRequestCue: View {
    var body: some View {
        WorkboardTourCue(symbol: "paperclip", tint: AppColors.brandAmber) {
            Text(LocalizedStringResource(
                "workdesk.tour.example.task", defaultValue: "Draft a clearer homepage."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            WorkboardTourMaterialCount()
        }
    }
}

private struct WorkboardTourMaterialCount: View {
    var body: some View {
        Text(LocalizedStringResource(
            "workdesk.tour.example.project.count", defaultValue: "2 materials"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        .onboardingScaledFont(.subheadline)
        .foregroundStyle(AppColors.textSecondary)
    }
}
