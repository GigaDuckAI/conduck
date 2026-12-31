// SPDX-License-Identifier: Apache-2.0

// Conduck
// SidebarSettingsFooter.swift
//
// The chat sidebar keeps Settings pinned to the bottom. The host owns its
// presentation and keyboard shortcut. The full row is clickable on Mac,
// and its inset also responds to taps on iPad.

import SwiftUI

struct SidebarSettingsFooter: View {
    let onOpenSettings: () -> Void

    #if os(macOS)
    @State private var appIcon = highResAppIcon(size: 32)
    #endif

    var body: some View {
        VStack(spacing: 0) {
            Divider().overlay(AppColors.border)
            Button(action: onOpenSettings) {
                HStack(spacing: 10) {
                    icon
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 32, height: 32)
                        .accessibilityHidden(true)
                    Text(LocalizedStringResource("menu.settings.short", defaultValue: "Settings", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppColors.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(AppColors.textTertiary)
                        .accessibilityHidden(true)
                }
                #if !os(macOS)
                .padding(12)
                .contentShape(Rectangle())
                #endif
            }
            #if os(macOS)
            // The inset is inside the live frame so the footer remains
            // clickable and highlights all the way to its edges.
            .settingsRowButton(minHeight: 56, horizontalPadding: 12, washCornerRadius: 0)
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityIdentifier("toolbar.settings")
        }
        .background(AppColors.cardBackground)
    }

    private var icon: Image {
        #if os(macOS)
        Image(nsImage: appIcon)
        #else
        Image("conduck-app-mark")
        #endif
    }
}
