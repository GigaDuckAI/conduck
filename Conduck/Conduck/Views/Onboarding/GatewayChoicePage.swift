// SPDX-License-Identifier: Apache-2.0

// Conduck
// GatewayChoicePage.swift
//
// These two short steps have no pinned footer. Center the choices together,
// reserving the guide's Back and Close controls. A split window can be much
// narrower than its device, so use the actual available size for both axes.

import SwiftUI

enum GatewayChoiceStyle { case stacked, columns, short }

struct GatewayChoicePage<Cards: View, Help: View>: View {
    let mascot: String
    let title: Text
    @ViewBuilder let cards: (GatewayChoiceStyle) -> Cards
    @ViewBuilder let help: () -> Help

    @Environment(\.onboardingChromeInset) private var chromeInset
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let short = size.height < 500
            let horizontal = size.width >= 550 && short && typeSize <= .large
            let columns = size.width >= 760 && !short && typeSize <= .xxLarge
            let margin: CGFloat = size.width < 380 ? 16 : (columns ? 40 : 24)
            let top = short ? min(chromeInset, 60) : chromeInset
            let bottom = short ? 8 : min(chromeInset + 16, size.height * 0.11)
            let page = horizontal
                ? AnyLayout(HStackLayout(spacing: 32))
                : AnyLayout(VStackLayout(spacing: short ? 18 : (columns ? 44 : 34)))
            let choices = columns
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 24))
                : AnyLayout(VStackLayout(spacing: short ? 12 : 18))

            ScrollView {
                page {
                    VStack(spacing: short ? 12 : 24) {
                        Image(mascot)
                            .resizable()
                            .scaledToFit()
                            .frame(height: mascotHeight(in: size))
                            .shadow(color: .black.opacity(0.35), radius: 18, y: 9)
                            .accessibilityHidden(true)
                        title
                            .font(.system(columns ? .largeTitle : (short ? .title2 : .title), weight: .bold))
                            .foregroundStyle(AppColors.textEmphasis)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .frame(width: horizontal ? size.width * 0.30 : nil)

                    VStack(spacing: short ? 8 : 18) {
                        choices { cards(columns ? .columns : (short ? .short : .stacked)) }
                            .fixedSize(horizontal: false, vertical: true)
                        help()
                    }
                }
                .frame(maxWidth: columns || horizontal ? 850 : 530)
                .padding(.horizontal, margin)
                .frame(maxWidth: .infinity, minHeight: max(0, size.height - top - bottom))
                .padding(.bottom, bottom)
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.top, top)
        }
    }

    private func mascotHeight(in size: CGSize) -> CGFloat {
        let height = min(265, size.height * 0.25, size.width * 0.52)
        return typeSize.isAccessibilitySize ? min(height, 100) : height
    }
}

struct GatewayChoiceCard: View {
    let style: GatewayChoiceStyle
    let icon: String
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource
    var emphasis = false
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    private var columns: Bool { style == .columns }
    private var short: Bool { style == .short }
    private var vertical: Bool { columns || typeSize.isAccessibilitySize }

    var body: some View {
        Button(action: action) {
            Group {
                if vertical {
                    VStack(alignment: .leading, spacing: 22) {
                        HStack {
                            symbol
                            Spacer()
                            arrow
                        }
                        .frame(minHeight: 44)
                        copy
                    }
                    .padding(columns ? 30 : 20)
                    .frame(maxWidth: .infinity, minHeight: columns ? 200 : nil, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    HStack(spacing: short ? 10 : 15) {
                        symbol.frame(width: 34)
                        copy
                        arrow
                    }
                    .padding(.horizontal, short ? 14 : 20)
                    .padding(.vertical, short ? 9 : 22)
                    .frame(maxWidth: .infinity, minHeight: short ? 76 : 112)
                }
            }
            .glassCardBackground(borderColor: emphasis ? Color.accentColor.opacity(0.6) : nil,
                                 borderWidth: emphasis ? 1.5 : 1)
        }
        .choiceCardButton(cornerRadius: 16)
    }

    private var symbol: some View {
        Image(systemName: icon)
            .font(.system(columns ? .largeTitle : .title, weight: .medium))
            .foregroundStyle(.tint)
            .accessibilityHidden(true)
    }

    private var arrow: some View {
        Image(systemName: "chevron.right")
            .font(.body.weight(.semibold))
            .foregroundStyle(AppColors.textTertiary)
            .accessibilityHidden(true)
    }

    private var copy: some View {
        VStack(alignment: .leading, spacing: short ? 4 : 7) {
            Text(title)
                #if os(macOS)
                .font(.system(columns ? .title : .title2, weight: .semibold))
                #else
                .font(.system(columns ? .title2 : (short ? .headline : .title3), weight: .semibold))
                #endif
                .foregroundStyle(AppColors.textPrimary)
            Text(subtitle)
                #if os(macOS)
                .font(.title3)
                #else
                .font(columns ? .body : (short ? .footnote : .subheadline))
                #endif
                .foregroundStyle(AppColors.textSecondary)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
