// SPDX-License-Identifier: Apache-2.0

// A native-name chooser is readable before the user chooses a UI language.
// Locale updates redraw existing views without recreating their identity,
// preserving drafts, navigation and any in-flight capture.

import SwiftUI

struct AppLanguageEnvironment: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.locale, AppLanguageStore.shared.language.locale)
    }
}

extension View {
    func appLanguageEnvironment() -> some View { modifier(AppLanguageEnvironment()) }
}

struct AppLanguageGate<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        Group {
            if AppLanguageStore.shared.selection == nil {
                AppLanguageWelcomeView()
            } else {
                content()
            }
        }
        .appLanguageEnvironment()
    }
}

struct AppLanguageWelcomeView: View {
    @State private var language = AppLanguage.suggested()

    var body: some View {
        ZStack {
            SetupAtmosphereBackground()
            TutorialPage {
                VStack(spacing: 16) {
                    Image(systemName: "globe")
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 88, maxHeight: 88)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(LocalizedStringResource("appLanguage.welcome.title", defaultValue: "Choose your language", locale: language.locale, bundle: .atURL(AppLocalization.bundle(for: language, in: .main).bundleURL)))
                        .onboardingScaledFont(.title, weight: .bold)
                        .accessibilityAddTraits(.isHeader)
                    Text(LocalizedStringResource("appLanguage.welcome.detail", defaultValue: "You can change this anytime in Settings.", locale: language.locale, bundle: .atURL(AppLocalization.bundle(for: language, in: .main).bundleURL)))
                        .onboardingScaledFont(.body)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
            } details: {
                VStack(spacing: 0) {
                    ForEach(AppLanguage.allCases) { option in
                        Button {
                            language = option
                        } label: {
                            HStack {
                                Text(verbatim: option.nativeName)
                                    .onboardingScaledFont(.body, weight: .medium)
                                Spacer()
                                Image(systemName: language == option ? "checkmark.circle.fill" : "circle")
                                    .font(.title2)
                                    .foregroundStyle(language == option ? Color.accentColor : AppColors.textTertiary)
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: 52)
                            .padding(.horizontal, 16)
                            #if os(iOS)
                            .contentShape(Rectangle())
                            #endif
                        }
                        .settingsRowButton()
                        .accessibilityAddTraits(language == option ? .isSelected : [])
                        if option != AppLanguage.allCases.last {
                            Divider().padding(.horizontal, 16)
                        }
                    }
                }
                .padding(6)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(LocalizedStringResource("appLanguage.label", defaultValue: "App language", locale: language.locale, bundle: .atURL(AppLocalization.bundle(for: language, in: .main).bundleURL))))
                .glassCardBackground()
            } footer: {
                Button {
                    AppLanguageStore.shared.select(language)
                } label: {
                    Text(LocalizedStringResource("appLanguage.continue", defaultValue: "Continue", locale: language.locale, bundle: .atURL(AppLocalization.bundle(for: language, in: .main).bundleURL)))
                        .onboardingScaledFont(.headline)
                        .foregroundStyle(AppColors.textEmphasis)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14))
                }
                .primaryCTAButton()
            }
        }
        .environment(\.locale, language.locale)
        .accessibilityIdentifier("app-language-welcome")
    }
}

struct AppLanguageSettingsSection: View {
    @State private var language = AppLanguageStore.shared.language

    var body: some View {
        Section {
            Picker(selection: Binding(get: { language }, set: { choice in
                language = choice
                AppLanguageStore.shared.select(choice)
            })) {
                ForEach(AppLanguage.allCases) { option in
                    Text(verbatim: option.nativeName).tag(option)
                }
            } label: {
                Text(LocalizedStringResource("appLanguage.label", defaultValue: "App language", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
            .pickerStyle(.menu)
        } header: {
            Text(LocalizedStringResource("appLanguage.section", defaultValue: "Language", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        } footer: {
            Text(LocalizedStringResource("appLanguage.settings.detail", defaultValue: "Applies to this device. Apple Watch and CarPlay use the connected iPhone’s language.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
        .onReceive(NotificationCenter.default.publisher(for: .appLanguageDidChange)) { _ in
            language = AppLanguageStore.shared.language
        }
    }
}
