// SPDX-License-Identifier: Apache-2.0

// The Settings and About link shared by iPhone, iPad and Mac. Opens the configured
// App Store review page only when selected. Community builds have no listing.
// Choosing this manual route also retires the optional automatic request.

import SwiftUI

struct AppReviewLink: View {
    @Environment(\.openURL) private var openURL
    // On iPad the sidebar action sits outside the Form that normally
    // supplies the row's insets and hit area.
    #if os(iOS)
    var inSidebar = false
    #endif

    var body: some View {
        if let url = Constants.appStoreReviewURL {
            reviewButton(url: url)
        }
    }

    private func reviewButton(url: URL) -> some View {
        Button {
            AppReviewUsage.shared.suppressRequests()
            openURL(url)
        } label: {
            HStack {
                Label {
                    Text(LocalizedStringResource("settings.about.review.title", defaultValue: "Write a Review", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "star")
                        .foregroundStyle(AppColors.brandAmber)
                }
                Spacer(minLength: 6)
                Image(systemName: "arrow.up.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .foregroundStyle(.primary)
            #if os(iOS)
            .padding(.horizontal, inSidebar ? 20 : 0)
            .frame(maxWidth: .infinity, minHeight: inSidebar ? 48 : nil)
            .contentShape(Rectangle())
            #endif
        }
        #if os(macOS)
        .settingsCardRowButton()
        #endif
        .accessibilityHint(Text(LocalizedStringResource(
            "settings.about.review.openHint", defaultValue: "Opens the App Store.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
    }
}
