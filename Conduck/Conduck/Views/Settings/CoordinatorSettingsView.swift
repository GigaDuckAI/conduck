// SPDX-License-Identifier: Apache-2.0

// Coordinator is configured independently of the default gateway. A profile
// describes what the user wants a connection to handle. The gateway's kind,
// badge and model identify it here but never establish tool permissions.
// Open the editor on a frozen candidate so a connection replaced during an
// edit cannot inherit the draft. Only an explicit Save publishes the profile.

import SwiftUI

extension CoordinatorIssue {
    @MainActor var setupDescription: LocalizedStringResource {
        switch self {
        case .disabled:
            LocalizedStringResource("coordinator.settings.disabled", defaultValue: "Turn on Coordinator in Personal AI to route requests between gateways.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .proRequired:
            LocalizedStringResource("coordinator.settings.proRequired", defaultValue: "Use multiple gateways in one chat with Conduck Pro.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .noKey:
            LocalizedStringResource("coordinator.settings.noKey", defaultValue: "Check the routing model and its credentials in Coordinator settings.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .tooFew:
            LocalizedStringResource("coordinator.settings.tooFew", defaultValue: "Include at least two gateways and give each a role or description.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .tooMany:
            LocalizedStringResource("coordinator.settings.tooMany", defaultValue: "Include up to 24 gateways in Coordinator.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .duplicate:
            LocalizedStringResource("coordinator.settings.duplicate", defaultValue: "Two gateways have the same role. Describe what makes each one different.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }
}

private enum CoordinatorSettingsCopy {
    static var title: LocalizedStringResource {
        LocalizedStringResource("coordinator.settings.title", defaultValue: "Coordinator", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    static var about: GatewayFieldTip {
        GatewayFieldTip(
            symbol: "arrow.triangle.branch",
            accessibilityLabel: LocalizedStringResource("coordinator.settings.about", defaultValue: "About Coordinator", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
            title: title,
            message: LocalizedStringResource("coordinator.settings.aboutBody", defaultValue: "Choose Coordinator in the top bar to see replies from several gateways in one place. Return to Main chat anytime or start a new Coordinator chat for another topic. Each gateway sees only its own task history. Direct chats skip routing.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        )
    }

    static func mode(automatic: Bool) -> LocalizedStringResource {
        automatic
            ? LocalizedStringResource("coordinator.settings.automatic", defaultValue: "Automatic", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
            : LocalizedStringResource("coordinator.settings.review", defaultValue: "Review first", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }
}

/// Keep the Personal AI list light. The credentials and profiles are read
/// only inside the sheet, never to display the on/off preference.
struct CoordinatorSettingsEntry: View {
    let openRouter: () -> Void
    @State private var presented = false
    @State private var configureKey = false
    @State private var enabled = false

    var body: some View {
        Button { presented = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundStyle(AppColors.brandAmber)
                    .accessibilityHidden(true)
                Text(CoordinatorSettingsCopy.title)
                    .foregroundStyle(AppColors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if ProSubscriptionStore.shared.hasProAccess {
                    Text(enabled
                        ? LocalizedStringResource("coordinator.settings.on", defaultValue: "On", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                        : LocalizedStringResource("coordinator.settings.off", defaultValue: "Off", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .foregroundStyle(enabled ? AppColors.brandAmber : AppColors.textTertiary)
                } else {
                    Text(verbatim: "Pro").font(.caption.weight(.semibold))
                        .foregroundStyle(AppColors.textTertiary)
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(AppColors.textTertiary)
            }
            .contentShape(Rectangle())
        }
        .settingsCardRowButton()
        .accessibilityIdentifier("settings.personalAI.coordinator")
        .task { enabled = await SettingsManager.shared.coordinatorEnabled() }
        .onReceive(NotificationCenter.default.publisher(for: .coordinatorSettingsDidChange)) { _ in
            Task { enabled = await SettingsManager.shared.coordinatorEnabled() }
        }
        .sheet(isPresented: $presented, onDismiss: {
            if configureKey {
                configureKey = false
                openRouter()
            }
        }) {
            CoordinatorSettingsView(openRouter: { configureKey = true })
        }
    }
}

extension CoordinatorConfiguration {
    var displayModel: String {
        if provider == .decisions, model == Self.defaultModel { return "Gemini Decision 2" }
        if let host = chatURL?.host { return "\(host) · \(model)" }
        return model
    }
}

struct CoordinatorSettingsView: View {
    var openRouter: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var roster: CoordinatorRoster?
    @State private var customs: [CustomGateway] = []
    @State private var refreshID = 0
    @State private var updating = false
    @State private var startsHere = false
    @State private var showingPro = false
    @State private var showingProvider = false
    @State private var showingTest = false
    @State private var removing: CoordinatorRoster?
    @State private var removalFailed = false
    @State private var editing: CoordinatorCandidate?
    #if os(iOS)
    @State private var showingShortcut = false
    @State private var speaksPrompts = false
    @State private var speaksShortReplies = false
    #endif

    var body: some View {
        NavigationStack {
            PlatformSettingsForm {
                if let roster {
                    preference(roster)
                    if roster.hasPro { routing(roster) }
                    gateways(roster)
                    #if os(iOS)
                    if roster.hasPro { voiceSettings(roster) }
                    #endif
                    if roster.configuration.provider == .custom { removeEndpoint(roster) }
                } else {
                    Section { ProgressView().frame(maxWidth: .infinity).settingsCardPassiveRow() }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(AppColors.gradientStart)
            .navigationTitle(Text(CoordinatorSettingsCopy.title))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(LocalizedStringResource("common.done", defaultValue: "Done", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) { dismiss() }
                }
            }
        }
        .tint(AppColors.brandAmber)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(width: 540, height: 600)
        #endif
        .task(id: refreshID) {
            let current = await SettingsManager.shared.coordinatorRoster()
            let badges = await SettingsManager.shared.customGateways()
            let launch = await SettingsManager.shared.coordinatorStartsHere()
            #if os(iOS)
            let speak = await SettingsManager.shared.coordinatorSpeaksPrompts()
            let replies = await SettingsManager.shared.coordinatorSpeaksShortReplies()
            #endif
            guard !Task.isCancelled else { return }
            #if os(iOS)
            speaksPrompts = speak
            speaksShortReplies = replies
            #endif
            startsHere = launch
            roster = current
            customs = badges
        }
        .onReceive(NotificationCenter.default.publisher(for: .coordinatorSettingsDidChange)) { _ in refreshID += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .settingsDidChangeRemotely)) { _ in refreshID += 1 }
        .onChange(of: phase) { if phase == .active { refreshID += 1 } }
        .onChange(of: ProSubscriptionStore.shared.hasProAccess) { refreshID += 1 }
        #if os(iOS)
        .sheet(isPresented: $showingShortcut) { CoordinatorShortcutGuide() }
        #endif
        .sheet(isPresented: $showingPro, onDismiss: { refreshID += 1 }) { ProPaywallView() }
        .sheet(isPresented: $showingProvider, onDismiss: { refreshID += 1 }) {
            if let roster { CoordinatorProviderEditor(roster: roster) }
        }
        .sheet(isPresented: $showingTest, onDismiss: { refreshID += 1 }) {
            if let roster { CoordinatorTestView(roster: roster) }
        }
        .sheet(item: $editing, onDismiss: { refreshID += 1 }) { candidate in
            CoordinatorProfileEditor(candidate: candidate, customs: customs)
        }
    }

    private func preferenceBinding(_ value: Bool, save: @escaping @MainActor (Bool) async -> Void) -> Binding<Bool> {
        Binding(get: { value }, set: { choice in
            guard !updating, choice != value else { return }
            updating = true
            Task {
                await save(choice)
                refreshID += 1
                updating = false
            }
        })
    }

    #if os(iOS)
    private func voiceSettings(_ roster: CoordinatorRoster) -> some View {
        let names = roster.eligible.map(\.voiceName)
        let namesAreValid = CoordinatorVoiceSession.canUse(names)
        let needsSetup = roster.issue != nil || !namesAreValid
        return Section {
            Button { showingShortcut = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .foregroundStyle(AppColors.brandAmber)
                    Text(LocalizedStringResource("coordinator.settings.actionButton", defaultValue: "Set up the Action Button", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .foregroundStyle(AppColors.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(AppColors.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .settingsCardRowButton()
            .accessibilityIdentifier("settings.coordinator.shortcut")
            CoordinatorSwitch(
                title: LocalizedStringResource("coordinator.settings.speak", defaultValue: "Speak shortcut prompts", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                enabled: preferenceBinding(speaksPrompts) { await SettingsManager.shared.setCoordinatorSpeaksPrompts($0) }
            )
            .disabled(updating || (!speaksPrompts && needsSetup))
            .accessibilityIdentifier("settings.coordinator.speak")
            CoordinatorSwitch(
                title: LocalizedStringResource("coordinator.settings.speakReplies", defaultValue: "Speak short replies on this device", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                enabled: preferenceBinding(speaksShortReplies) { await SettingsManager.shared.setCoordinatorSpeaksShortReplies($0) }
            )
            .disabled(updating || (!speaksShortReplies && needsSetup))
            .accessibilityIdentifier("settings.coordinator.speakReplies")
        } header: {
            Text(LocalizedStringResource("coordinator.settings.shortcuts", defaultValue: "Shortcuts", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        } footer: {
            VStack(alignment: .leading, spacing: 5) {
                if !namesAreValid && names.count >= 2 {
                    Text(LocalizedStringResource("coordinator.voice.names", defaultValue: "Choose a short, distinct spoken name for each gateway in Personal AI.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .foregroundStyle(AppColors.brandAmber)
                }
                Text(LocalizedStringResource("coordinator.settings.voiceHint", defaultValue: "A cloud voice receives the words it reads, including gateway names in prompts and any replies you allow.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                Text(LocalizedStringResource("coordinator.settings.shortRepliesHint", defaultValue: "The shortcut can speak short replies that arrive while it runs. Check Main chat or notifications for longer or later replies.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
    #endif

    @ViewBuilder
    private func modePicker(_ selection: Binding<Bool>) -> some View {
        let label = Text(LocalizedStringResource("coordinator.settings.mode", defaultValue: "Sending mode", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        // Make room for translated labels at the largest text sizes.
        if typeSize.isAccessibilitySize {
            Picker(selection: selection) {
                ForEach([false, true], id: \.self) { option in
                    Text(CoordinatorSettingsCopy.mode(automatic: option)).tag(option)
                }
            } label: { label }
            .pickerStyle(.inline)
        } else {
            SettingsSegmentedPicker(
                selection: selection, options: [false, true],
                label: label,
                title: { Text(CoordinatorSettingsCopy.mode(automatic: $0)) }
            )
        }
    }

    private func deliveryMode(_ roster: CoordinatorRoster) -> some View {
        let selection = preferenceBinding(roster.automatic) { await SettingsManager.shared.setCoordinatorAutomatic($0, for: roster.configuration) }
        return VStack(alignment: .leading, spacing: 8) {
            modePicker(selection)
                .accessibilityIdentifier("settings.coordinator.mode")
            Text(roster.automatic
                ? LocalizedStringResource("coordinator.settings.automaticHint", defaultValue: "Clear matches go straight to a gateway. If unsure, Coordinator asks you.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                : LocalizedStringResource("coordinator.settings.reviewHint", defaultValue: "Confirm each send. Automatic skips confirmation for clear matches.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.footnote)
                .foregroundStyle(AppColors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .settingsCardPassiveRow()
        .disabled(updating || (!roster.automatic && roster.issue != nil))
    }

    private func preference(_ roster: CoordinatorRoster) -> some View {
        Section {
            if roster.hasPro || roster.enabled {
                CoordinatorSwitch(
                    title: LocalizedStringResource("coordinator.settings.enable", defaultValue: "Use Coordinator", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                    enabled: preferenceBinding(roster.enabled) { await SettingsManager.shared.setCoordinatorEnabled($0) }
                )
                .disabled(updating)
                .accessibilityIdentifier("settings.coordinator.enabled")
            }
            if roster.hasPro && roster.enabled && (roster.issue == nil || startsHere || roster.automatic) {
                CoordinatorSwitch(
                    title: LocalizedStringResource("coordinator.settings.start", defaultValue: "Open Main chat on launch", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                    enabled: preferenceBinding(startsHere) { await SettingsManager.shared.setCoordinatorStartsHere($0) }
                )
                .disabled(updating || (!startsHere && roster.issue != nil))
                .accessibilityIdentifier("settings.coordinator.start")
                if roster.configuration.supportsAutomatic { deliveryMode(roster) }
            }
            if !roster.hasPro {
                Button { showingPro = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.triangle.branch").foregroundStyle(AppColors.brandAmber)
                        Text(CoordinatorIssue.proRequired.setupDescription)
                            .foregroundStyle(AppColors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(AppColors.textTertiary)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .settingsCardRowButton()
            }
        } header: {
            HStack(spacing: 0) {
                Text(LocalizedStringResource("coordinator.settings.device", defaultValue: "On this device", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                InfoTipButton(tip: CoordinatorSettingsCopy.about)
                    .accessibilityIdentifier("settings.coordinator.about")
            }
        } footer: {
            if roster.hasPro && !roster.enabled {
                Text(LocalizedStringResource("coordinator.settings.intro", defaultValue: "Choose Coordinator in the top bar to use several gateways in one chat.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
        }
    }

    private func routing(_ roster: CoordinatorRoster) -> some View {
        let config = roster.configuration
        return Section {
            Button { showingProvider = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: config.provider == .custom ? "server.rack" : "cpu")
                        .foregroundStyle(AppColors.brandAmber)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(config.provider.title).foregroundStyle(AppColors.textPrimary)
                        Text(verbatim: config.displayModel)
                            .font(.subheadline)
                            .foregroundStyle(AppColors.textSecondary)
                            .lineLimit(2)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(AppColors.textTertiary)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .settingsCardRowButton(minHeight: 60)
            .accessibilityIdentifier("settings.coordinator.provider")
            if !roster.hasKey {
                if config.provider != .custom, let openRouter {
                    Button {
                        openRouter()
                        dismiss()
                    } label: {
                        Label(LocalizedStringResource("coordinator.settings.connect", defaultValue: "Set up OpenRouter", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "key")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(AppColors.brandAmber)
                            .contentShape(Rectangle())
                    }
                    .settingsCardRowButton()
                } else {
                    Text(CoordinatorIssue.noKey.setupDescription)
                        .font(.footnote).foregroundStyle(AppColors.brandAmber)
                        .fixedSize(horizontal: false, vertical: true)
                        .settingsCardPassiveRow()
                }
            }
            if roster.issue == nil {
                Button { showingTest = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "testtube.2").foregroundStyle(AppColors.brandAmber)
                            .accessibilityHidden(true)
                        Text(CoordinatorTestView.title).foregroundStyle(AppColors.textPrimary)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(AppColors.textTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .settingsCardRowButton()
                .accessibilityIdentifier("settings.coordinator.test")
            }
        } header: {
            Text(LocalizedStringResource("coordinator.settings.routingModel", defaultValue: "Routing model", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        } footer: {
            VStack(alignment: .leading, spacing: 5) {
                if !config.supportsAutomatic {
                    Text(LocalizedStringResource("coordinator.settings.reviewOnly", defaultValue: "Chat models always ask you to confirm the destination.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
                Text(LocalizedStringResource("coordinator.settings.privacy", defaultValue: "This provider receives your request, clues, gateway roles and the first 96 characters of up to four tasks in this chat. Replies stay with their task.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func removeEndpoint(_ roster: CoordinatorRoster) -> some View {
        let title = LocalizedStringResource("coordinator.settings.forget", defaultValue: "Forget custom endpoint", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        return Section {
            Button(role: .destructive) { removing = roster } label: {
                Label(title, systemImage: "trash")
                    .foregroundStyle(AppColors.error)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .settingsCardRowButton()
            .disabled(updating)
            .confirmationDialog(Text(title), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { previous in
                Button(title, role: .destructive) {
                    updating = true
                    Task {
                        removalFailed = !(await SettingsManager.shared.forgetCoordinatorEndpoint(replacing: previous))
                        updating = false
                        refreshID += 1
                    }
                }
            } message: { _ in
                Text(LocalizedStringResource("coordinator.settings.forgetBody", defaultValue: "This removes the custom routing address and key from this device and turns off Coordinator. Your chats and gateway roles stay saved.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
            .alert(LocalizedStringResource("coordinator.settings.forgetFailed", defaultValue: "Couldn’t remove the custom endpoint. Check your settings and try again.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), isPresented: $removalFailed) {}
        }
    }

    private func gateways(_ roster: CoordinatorRoster) -> some View {
        Section {
            if roster.candidates.isEmpty {
                Text(LocalizedStringResource("coordinator.settings.empty", defaultValue: "Connect gateways in Personal AI to describe their roles here.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .foregroundStyle(AppColors.textSecondary)
                    .settingsCardPassiveRow()
            }
            ForEach(roster.candidates) { candidate in
                Button { editing = candidate } label: {
                    HStack(spacing: 12) {
                        CoordinatorIdentity(candidate: candidate, customs: customs)
                        if candidate.profile.included {
                            Image(systemName: "checkmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppColors.brandAmber)
                                .accessibilityHidden(true)
                        }
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(AppColors.textTertiary)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .settingsCardRowButton(minHeight: 60)
                .accessibilityAddTraits(candidate.profile.included ? .isSelected : [])
                .accessibilityIdentifier("settings.coordinator.gateway.\(candidate.ref.rawString)")
            }
        } header: {
            Text(LocalizedStringResource("coordinator.settings.gateways", defaultValue: "Gateway roles", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        } footer: {
            if !roster.candidates.isEmpty {
                if let issue = roster.selectionIssue {
                    Text(issue.setupDescription)
                } else {
                    Text(LocalizedStringResource("coordinator.settings.editHint", defaultValue: "Coordinator can use the checked gateways.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
            }
        }
    }
}

private struct CoordinatorIdentity: View {
    let candidate: CoordinatorCandidate
    let customs: [CustomGateway]
    var editing = false

    private var kind: LocalizedStringResource {
        switch candidate.ref {
        case .builtin(.openrouter):
            LocalizedStringResource("coordinator.settings.hosted", defaultValue: "Hosted chat model", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .custom:
            LocalizedStringResource("coordinator.settings.custom", defaultValue: "Custom connection", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        default:
            LocalizedStringResource("coordinator.settings.agent", defaultValue: "Agent gateway", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }

    private var detail: String {
        if editing, let model = candidate.snapshot.model, !model.isEmpty {
            return [String(localized: kind), model].joined(separator: " · ")
        }
        let labels = CoordinatorCapability.available(for: candidate.ref)
            .filter { candidate.profile.capabilities.contains($0) }
            .map { String(localized: $0.title) }
        if !editing {
            if !labels.isEmpty { return labels.joined(separator: " · ") }
            if !candidate.profile.notes.isEmpty { return candidate.profile.notes }
        }
        return String(localized: kind)
    }

    var body: some View {
        HStack(spacing: 12) {
            GatewayBadge(ref: candidate.ref, customs: customs, diameter: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: candidate.name)
                    .font(.body.weight(.medium)).foregroundStyle(AppColors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: detail)
                    .font(.footnote).foregroundStyle(AppColors.textSecondary)
                    .lineLimit(editing ? nil : 2)
            }
            Spacer(minLength: 0)
        }
    }
}

struct CoordinatorSwitch: View {
    let title: LocalizedStringResource
    @Binding var enabled: Bool

    private var toggle: some View {
        Toggle(isOn: $enabled) { Text(title).fixedSize(horizontal: false, vertical: true) }
            .toggleStyle(.switch).tint(AppColors.brandAmber)
    }

    var body: some View {
        #if os(macOS)
        Button { enabled.toggle() } label: {
            HStack {
                Text(title).foregroundStyle(AppColors.textPrimary)
                Spacer()
                toggle.labelsHidden().allowsHitTesting(false)
            }
        }
        .settingsCardRowButton()
        .accessibilityRepresentation { toggle }
        #else
        toggle
        #endif
    }
}

private struct CoordinatorProfileEditor: View {
    let candidate: CoordinatorCandidate
    let customs: [CustomGateway]
    @Environment(\.dismiss) private var dismiss
    @State private var draft: CoordinatorProfile
    @State private var saving = false
    @State private var failed = false
    @State private var confirmingDiscard = false
    @ScaledMetric(relativeTo: .footnote) private var roleWidth: CGFloat = 135

    init(candidate: CoordinatorCandidate, customs: [CustomGateway]) {
        self.candidate = candidate
        self.customs = customs
        var profile = candidate.profile
        // New profiles are included only after the user picks a task or
        // writes a description and saves. Preserve a deliberate exclusion.
        if profile == CoordinatorProfile() { profile.included = true }
        _draft = State(initialValue: profile)
    }

    private var hasRole: Bool { draft.role(for: candidate.ref) != nil }
    private var dirty: Bool {
        if candidate.profile == CoordinatorProfile(), draft.capabilities.isEmpty, draft.notes.isEmpty, draft.voiceAlias == nil {
            return false
        }
        return draft != candidate.profile
    }
    private var validAlias: Bool {
        guard let alias = draft.normalized(for: candidate.ref).voiceAlias else { return true }
        return CoordinatorVoiceSession.canUse([alias])
    }

    private var canSave: Bool {
        !saving && dirty && validAlias && draft.notes.count <= CoordinatorProfile.notesLimit && (!draft.included || hasRole)
    }

    var body: some View {
        NavigationStack {
            PlatformSettingsForm {
                Section {
                    CoordinatorIdentity(candidate: candidate, customs: customs, editing: true)
                        .settingsCardPassiveRow()
                    CoordinatorSwitch(
                        title: LocalizedStringResource("coordinator.settings.include", defaultValue: "Include in Coordinator", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                        enabled: $draft.included
                    )
                }
                descriptionSection
                #if os(iOS)
                aliasSection
                #endif
                tasksSection
            }
            .disabled(saving)
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(AppColors.gradientStart)
            .navigationTitle(Text(LocalizedStringResource("coordinator.settings.editor", defaultValue: "Gateway role", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedStringResource("common.cancel", defaultValue: "Cancel", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) {
                        if dirty { confirmingDiscard = true } else { dismiss() }
                    }
                    .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(LocalizedStringResource("common.save", defaultValue: "Save", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), action: save)
                        .disabled(!canSave)
                        .accessibilityIdentifier("settings.coordinator.save")
                }
            }
        }
        .interactiveDismissDisabled(dirty || saving)
        .tint(AppColors.brandAmber)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(width: 540, height: 565)
        #endif
        .alert(LocalizedStringResource("settings.editor.discard.title", defaultValue: "Discard changes?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), isPresented: $confirmingDiscard) {
            Button(LocalizedStringResource("settings.editor.discard.confirm", defaultValue: "Discard", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), role: .destructive) { dismiss() }
            Button(LocalizedStringResource("settings.editor.discard.keepEditing", defaultValue: "Keep Editing", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), role: .cancel) {}
        }
        .alert(LocalizedStringResource("coordinator.settings.changed", defaultValue: "Couldn’t save this role", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), isPresented: $failed) {
            Button(LocalizedStringResource("settings.editor.discard.keepEditing", defaultValue: "Keep Editing", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), role: .cancel) {}
        } message: {
            Text(LocalizedStringResource("coordinator.settings.changedBody", defaultValue: "The gateway or its role may have changed. Copy any text you want to keep, then reopen the gateway.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }

    #if os(iOS)
    private var aliasSection: some View {
        let title = LocalizedStringResource("coordinator.settings.alias", defaultValue: "Spoken name (optional)", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        return Section {
            TextField("", text: Binding(get: { draft.voiceAlias ?? "" }, set: { draft.voiceAlias = $0.isEmpty ? nil : $0 }),
                      prompt: Text(verbatim: candidate.name))
                .labelsHidden()
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .accessibilityLabel(Text(title))
                .accessibilityIdentifier("settings.coordinator.voiceAlias")
                .settingsCardPassiveRow()
        } header: {
            Text(title)
        } footer: {
            if !validAlias {
                Text(LocalizedStringResource("coordinator.settings.aliasInvalid", defaultValue: "Use a short name with letters, up to 16 characters. Avoid commands, symbols and addresses.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .foregroundStyle(AppColors.brandAmber)
            } else {
                Text(LocalizedStringResource("coordinator.settings.aliasHint", defaultValue: "Give this gateway a name you can say, like Office. Shortcuts use this name for confirmations.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
        }
    }
    #endif

    private var descriptionSection: some View {
        Section {
            TextField(
                "", text: $draft.notes,
                prompt: candidate.ref == .builtin(.openrouter)
                    ? Text(CoordinatorCapability.writing.title)
                    : Text(LocalizedStringResource("coordinator.settings.example", defaultValue: "For example, “Handles the studio inbox, never my personal mail.”", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)),
                axis: .vertical
            )
            .labelsHidden()
            .textFieldStyle(.plain)
            .lineLimit(2...5)
            .accessibilityLabel(Text(LocalizedStringResource("coordinator.settings.notes", defaultValue: "Description (optional)", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
            .accessibilityIdentifier("settings.coordinator.notes")
            .settingsCardPassiveRow()
        } header: {
            HStack {
                Text(LocalizedStringResource("coordinator.settings.notes", defaultValue: "Description (optional)", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                Spacer()
                Text(verbatim: "\(draft.notes.count)/\(CoordinatorProfile.notesLimit)")
                    .monospacedDigit()
                    .foregroundStyle(draft.notes.count > CoordinatorProfile.notesLimit ? Color.red : AppColors.textTertiary)
            }
        } footer: {
            Text(LocalizedStringResource("coordinator.settings.notesHint", defaultValue: "Describe the accounts, projects or limits that set this gateway apart. Leave out secrets and server addresses.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }

    private var tasksSection: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: roleWidth), spacing: 8)], spacing: 8) {
                ForEach(CoordinatorCapability.available(for: candidate.ref), id: \.self) { role in
                    roleButton(role)
                }
            }
            .settingsCardPassiveRow()
        } header: {
            Text(LocalizedStringResource("coordinator.settings.tasks", defaultValue: "What should it handle?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        } footer: {
            if candidate.ref == .builtin(.openrouter) {
                Text(LocalizedStringResource("coordinator.settings.hostedHint", defaultValue: "Hosted chat can answer questions and write text. It can’t access your accounts or run tools.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            } else {
                Text(LocalizedStringResource("coordinator.settings.tasksHint", defaultValue: "Choose the tasks this gateway already handles, or describe it above. Selecting a task doesn’t grant access.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
        }
    }

    private func roleButton(_ role: CoordinatorCapability) -> some View {
        let selected = draft.capabilities.contains(role)
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button {
            if selected { draft.capabilities.remove(role) } else { draft.capabilities.insert(role) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: selected ? "checkmark.circle.fill" : role.icon)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(role.title)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .foregroundStyle(selected ? AppColors.brandAmber : AppColors.textPrimary)
            .background(selected ? AppColors.brandAmber.opacity(0.1) : AppColors.cardBackgroundElevated, in: shape)
            .overlay(shape.strokeBorder(selected ? AppColors.brandAmber.opacity(0.65) : AppColors.borderSubtle))
        }
        .choiceCardButton(cornerRadius: 9)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.coordinator.task.\(role.rawValue)")
    }

    private func save() {
        guard canSave else { return }
        saving = true
        let profile = draft.normalized(for: candidate.ref)
        Task {
            let saved = await SettingsManager.shared.setCoordinatorProfile(
                profile, reviewing: candidate.snapshot, replacing: candidate.profile
            )
            saving = false
            if saved { dismiss() } else { failed = true }
        }
    }
}

#if os(iOS)
/// The shortcut uses Apple dictation for input. Keeping the two steps visible
/// here helps people avoid wiring an unsent draft into ordinary GigaAction.
struct CoordinatorShortcutGuide: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label {
                            Text(LocalizedStringResource("coordinator.voice.action", defaultValue: "Ask Coordinator", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                                .font(.title2.bold())
                        } icon: {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.title3.bold()).foregroundStyle(AppColors.brandAmber)
                        }
                        Text(LocalizedStringResource("coordinator.settings.guide.home", defaultValue: "The shortcut always uses Main chat. Ask a new question or follow up on a recent task.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .font(.callout).foregroundStyle(AppColors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    step("1", title: LocalizedStringResource("coordinator.settings.guide.create", defaultValue: "Create a shortcut", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                         body: LocalizedStringResource("coordinator.settings.guide.createBody", defaultValue: "In Shortcuts, add Dictate Text, then Ask Coordinator. Use the dictated text as the request. This uses Apple dictation.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    step("2", title: LocalizedStringResource("coordinator.settings.guide.assign", defaultValue: "Assign the button", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                         body: LocalizedStringResource("coordinator.settings.guide.assignBody", defaultValue: "Choose Shortcut in Action Button settings and select your shortcut. For Apple Watch Ultra, enable Show on Apple Watch and keep the paired iPhone reachable.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    step("3", title: LocalizedStringResource("coordinator.settings.guide.again", defaultValue: "Confirm when asked", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                         body: LocalizedStringResource("coordinator.settings.guide.againBody", defaultValue: "Press again on the same device within two minutes. You can also describe the gateway. A clue may be sent to your routing model.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    VStack(alignment: .leading, spacing: 10) {
                        Label(LocalizedStringResource("coordinator.settings.guide.sample", defaultValue: "“Send to Office”", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "waveform")
                            .font(.headline).foregroundStyle(AppColors.brandAmber)
                        Text(LocalizedStringResource("coordinator.settings.guide.send", defaultValue: "Use your gateway’s spoken name to send the original request. Say “Cancel” to discard it.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .font(.callout).foregroundStyle(AppColors.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(AppColors.cardBackground, in: RoundedRectangle(cornerRadius: 16))
                }
                .padding(22)
            }
            .background(AppColors.gradientStart)
            .foregroundStyle(AppColors.textPrimary)
            .navigationTitle(Text(LocalizedStringResource("coordinator.settings.shortcuts", defaultValue: "Shortcuts", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(LocalizedStringResource("common.done", defaultValue: "Done", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) { dismiss() }
                }
            }
        }
        .tint(AppColors.brandAmber)
        .preferredColorScheme(.dark)
    }

    private func step(_ number: String, title: LocalizedStringResource, body: LocalizedStringResource) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(verbatim: number)
                .font(.callout.weight(.semibold))
                .foregroundStyle(AppColors.brandAmber)
                .frame(width: 28, height: 28)
                .background(AppColors.brandAmber.opacity(0.13), in: Circle())
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(body).font(.callout).foregroundStyle(AppColors.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
#endif
