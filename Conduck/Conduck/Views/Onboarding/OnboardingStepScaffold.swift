// SPDX-License-Identifier: Apache-2.0

// Shared tutorial layout for first run, Settings guides and the Work tour.
// Size from the space the host actually offers, including split windows and
// the keyboard. Keep the primary action outside the scrolling instructions.
// An inset inside the scroll view used to hide the last lines at large type.

import SwiftUI

extension EnvironmentValues {
    /// Back and Close float above some guides. Keep their hit areas clear
    /// even while scrolling a long lesson.
    @Entry var onboardingChromeInset: CGFloat = 0
    @Entry var onboardingRegularSurface = false
    @Entry fileprivate var tutorialArtHeight: CGFloat = 200
}

struct TutorialPage<Illustration: View, Details: View, Footer: View>: View {
    @ViewBuilder let illustration: () -> Illustration
    @ViewBuilder let details: () -> Details
    @ViewBuilder let footer: () -> Footer

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.onboardingChromeInset) private var chrome

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let height = max(0, size.height - chrome)
            let short = height < 460
            let roomy = size.width >= 580 && !short && !typeSize.isAccessibilitySize
            let split = Illustration.self != EmptyView.self && typeSize <= .xxLarge
                && ((size.width >= 760 && size.width >= height) || (short && size.width >= 540))
            let margin: CGFloat = short || size.width < 380 ? 16 : (roomy ? 32 : 24)
            let artWidth = min(360, size.width * (short ? 0.29 : 0.36))
            let gap: CGFloat = short ? 12 : (roomy ? 32 : 24)

            HStack(spacing: short ? 20 : 44) {
                if split {
                    // The Work tour and language page include text here too.
                    TutorialScroll {
                        illustration()
                            .padding(.vertical, 8)
                    }
                    .frame(width: artWidth)
                }

                VStack(spacing: 0) {
                    TutorialScroll {
                        VStack(spacing: gap) {
                            if !split { illustration() }
                            VStack(spacing: short ? 12 : 20) {
                                details()
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .padding(.vertical, short ? 6 : 12)
                    }

                    if Footer.self != EmptyView.self {
                        // Cap the measured footer itself. A separate flexible
                        // frame would take half the page even for one button.
                        TutorialScroll(heightLimit: height * 0.52) {
                            footer()
                                .multilineTextAlignment(.center)
                                .padding(.vertical, short ? 6 : 12)
                        }
                        .layoutPriority(1)
                    }
                }
                .frame(maxWidth: min(Constants.Layout.buttonMaxWidth, roomy ? 520 : 480))
            }
            .padding(.horizontal, margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, chrome)
            .environment(\.onboardingRegularSurface, roomy)
            .environment(\.tutorialArtHeight, illustrationHeight(size.width, height, split: split))
        }
    }

    private func illustrationHeight(_ width: CGFloat, _ height: CGFloat, split: Bool) -> CGFloat {
        if typeSize.isAccessibilitySize { return min(100, height * 0.16) }
        if split { return min(width * 0.34, height * 0.68, 340) }
        return min(width * 0.55, height * 0.27, 310)
    }
}

/// A short scroll view takes only the height of its contents. This centers
/// the entire group instead of stranding the button at the bottom of a tall
/// window. Measure inside the scroll view, independent of the viewport cap.
private struct TutorialScroll<Content: View>: View {
    var heightLimit: CGFloat = .infinity
    @ViewBuilder var content: () -> Content
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            content()
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: {
                    contentHeight = $0
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .frame(maxHeight: min(contentHeight ?? .infinity, heightLimit))
    }
}

// MARK: - Typography and artwork

private struct OnboardingScaledFont: ViewModifier {
    let base: Font.TextStyle
    let weight: Font.Weight?
    let design: Font.Design
    @Environment(\.onboardingRegularSurface) private var regular

    func body(content: Content) -> some View {
        let style = regular ? expanded : base
        let emphasis = weight ?? (base == .headline ? .semibold : nil)
        content.font(.system(style, design: design, weight: emphasis))
    }

    /// Keep semantic styles so Dynamic Type continues to work.
    private var expanded: Font.TextStyle {
        switch base {
        case .caption2: .footnote
        case .caption: .subheadline
        case .footnote, .subheadline, .callout: .body
        case .headline, .body: .title3
        case .title3: .title2
        case .title2: .title
        case .title: .largeTitle
        default: base
        }
    }
}

private struct OnboardingCardPadding: ViewModifier {
    @Environment(\.onboardingRegularSurface) private var regular

    func body(content: Content) -> some View {
        content.padding(regular ? 24 : 18)
    }
}

private struct OnboardingMascot: ViewModifier {
    let hero: Bool
    @Environment(\.tutorialArtHeight) private var height

    func body(content: Content) -> some View {
        content
            .frame(height: hero ? height : height * 0.76)
            .shadow(color: .black.opacity(0.4), radius: 18, y: 9)
            .accessibilityHidden(true)
    }
}

extension View {
    func onboardingScaledFont(
        _ base: Font.TextStyle,
        weight: Font.Weight? = nil,
        design: Font.Design = .default
    ) -> some View {
        modifier(OnboardingScaledFont(base: base, weight: weight, design: design))
    }

    func onboardingCardPadding() -> some View {
        modifier(OnboardingCardPadding())
    }

    func onboardingMascot(hero: Bool = false) -> some View {
        modifier(OnboardingMascot(hero: hero))
    }
}

/// Text-only guides keep their native navigation toolbar. The column grows
/// to a comfortable reading width in a sheet or narrow split view.
struct TutorialReference<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                content()
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(22)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 620, minHeight: 380, idealHeight: 620)
        #endif
    }
}
