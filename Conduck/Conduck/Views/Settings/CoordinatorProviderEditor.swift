// SPDX-License-Identifier: Apache-2.0

// Coordinator routing is configured independently of the models used to answer
// messages. Like the gateway role editor, this sheet buffers edits until Save.
// Only the active provider is persisted. Keys never travel between endpoints.

import SwiftUI

extension CoordinatorProvider {
    @MainActor var title: LocalizedStringResource {
        switch self {
        case .decisions: LocalizedStringResource("coordinator.provider.decisions", defaultValue: "OpenRouter Decisions", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .chat: LocalizedStringResource("coordinator.provider.chat", defaultValue: "OpenRouter Chat", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .custom: LocalizedStringResource("coordinator.provider.custom", defaultValue: "Custom endpoint", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }
}

struct CoordinatorProviderEditor: View {
    // The parent can refresh while the sheet is open. Keep the snapshot the
    // draft was created from so a newer connection cannot inherit this key.
    @State private var roster: CoordinatorRoster
    @Environment(\.dismiss) private var dismiss
    @State private var draft: CoordinatorConfiguration
    @State private var drafts: [CoordinatorProvider: CoordinatorConfiguration] = [:]
    @State private var pendingKey = ""
    @State private var hostedReady: Bool?
    @State private var requestedCatalog = false
    @State private var showingSecret = false
    @State private var saving = false
    @State private var failed = false
    @State private var confirmingDiscard = false
    private enum Field { case url, model }
    @FocusState private var focused: Field?

    init(roster: CoordinatorRoster) {
        _roster = State(initialValue: roster)
        _draft = State(initialValue: roster.configuration)
    }

    private var configuration: CoordinatorConfiguration {
        var result = draft
        result.model = result.model.trimmingCharacters(in: .whitespacesAndNewlines)
        result.baseURL = result.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }

    private var hasStoredKey: Bool {
        roster.configuration.provider == .custom && roster.configuration.auth == .bearer && roster.hasKey
    }

    private var keepsKey: Bool {
        hasStoredKey && draft.provider == .custom && draft.auth == .bearer &&
            configuration.chatURL == roster.configuration.chatURL
    }

    private var dirty: Bool { configuration != roster.configuration || !pendingKey.isEmpty }

    private var canSave: Bool {
        guard !saving, dirty, configuration.isValid else { return false }
        return draft.provider != .custom || draft.auth == .none || keepsKey || !pendingKey.isEmpty
    }

    var body: some View {
        NavigationStack {
            PlatformSettingsForm {
                providerSection
                if draft.provider == .custom { connectionSection }
                modelSection
                if configuration != CoordinatorConfiguration() { resetSection }
            }
            .disabled(saving)
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(AppColors.gradientStart)
            .navigationTitle(Text(LocalizedStringResource("coordinator.provider.title", defaultValue: "Routing model", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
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
                        .accessibilityIdentifier("settings.coordinator.provider.save")
                }
            }
        }
        .interactiveDismissDisabled(dirty || saving)
        .tint(AppColors.brandAmber)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(width: 540, height: 600)
        #endif
        .task { hostedReady = await SettingsManager.shared.coordinatorHasHostedKey() }
        .sheet(isPresented: $showingSecret) {
            SecretEntrySheet(
                title: LocalizedStringResource("settings.stt.custom.key.sheet.title", defaultValue: "Enter API key", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                prompt: String(localized: LocalizedStringResource("settings.stt.custom.key.placeholder", defaultValue: "Paste your endpoint's API key", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)),
                initialValue: pendingKey,
                onCommit: { pendingKey = $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            )
        }
        .alert(LocalizedStringResource("settings.editor.discard.title", defaultValue: "Discard changes?", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), isPresented: $confirmingDiscard) {
            Button(LocalizedStringResource("settings.editor.discard.confirm", defaultValue: "Discard", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), role: .destructive) { dismiss() }
            Button(LocalizedStringResource("settings.editor.discard.keepEditing", defaultValue: "Keep Editing", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), role: .cancel) {}
        }
        .alert(LocalizedStringResource("coordinator.provider.error", defaultValue: "Couldn’t save the routing model", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), isPresented: $failed) {
            Button(LocalizedStringResource("settings.editor.discard.keepEditing", defaultValue: "Keep Editing", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), role: .cancel) {}
        } message: {
            Text(LocalizedStringResource("coordinator.provider.errorBody", defaultValue: "Check the connection details. If settings changed elsewhere, reopen this editor.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }

    private func select(_ provider: CoordinatorProvider) {
        guard provider != draft.provider else { return }
        focused = nil
        pendingKey = ""
        drafts[draft.provider] = draft
        draft = drafts[provider] ?? CoordinatorConfiguration(provider: provider, model: provider == .decisions ? CoordinatorConfiguration.defaultModel : "")
    }

    private func save() {
        guard canSave else { return }
        focused = nil
        saving = true
        let config = configuration
        let key = pendingKey.isEmpty ? nil : pendingKey
        Task {
            if await SettingsManager.shared.saveCoordinatorConfiguration(config, customToken: key, replacing: roster) {
                pendingKey = ""
                dismiss()
            } else {
                saving = false
                failed = true
            }
        }
    }

    private var providerSection: some View {
        Section {
            ForEach(CoordinatorProvider.allCases, id: \.self) { provider in
                let selected = draft.provider == provider
                Button { select(provider) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(AppColors.brandAmber)
                            .opacity(selected ? 1 : 0)
                            .frame(width: 18, alignment: .leading)
                            .accessibilityHidden(true)
                        Text(provider.title)
                            .foregroundStyle(AppColors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .settingsCardRowButton()
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("settings.coordinator.provider.\(provider.rawValue)")
            }
        } header: {
            Text(LocalizedStringResource("coordinator.provider.header", defaultValue: "Provider", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        } footer: {
            VStack(alignment: .leading, spacing: 5) {
                if draft.provider == .custom {
                    Text(LocalizedStringResource("coordinator.provider.customHint", defaultValue: "Use an OpenAI-compatible model server with structured outputs. An agent with tools could act on your requests.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                } else if hostedReady == false {
                    Text(LocalizedStringResource("coordinator.provider.setup.addConnection", defaultValue: "In Personal AI, open Guided Setup or Add connection, then choose Use OpenRouter.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .foregroundStyle(AppColors.warning)
                } else {
                    Text(LocalizedStringResource("coordinator.provider.hostedHint", defaultValue: "Uses your OpenRouter key. Your chat model stays the same.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
                if draft.provider != .decisions {
                    Text(LocalizedStringResource("coordinator.provider.review", defaultValue: "Chat models suggest a gateway. You confirm every send.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                } else if roster.automatic && dirty {
                    Text(LocalizedStringResource("coordinator.provider.autoReset", defaultValue: "Changing models switches sending to Review first.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
                if hasStoredKey && !keepsKey {
                    Text(LocalizedStringResource("coordinator.provider.removesKey", defaultValue: "Saving removes the previous custom API key from this device.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .foregroundStyle(AppColors.warning)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var connectionSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                let label = LocalizedStringResource("settings.stt.custom.url.label", defaultValue: "Endpoint base URL", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                Text(label).font(.subheadline)
                TextField("", text: Binding(get: { draft.baseURL }, set: {
                    if draft.baseURL != $0 { pendingKey = "" }
                    draft.baseURL = $0
                }), prompt: Text(verbatim: "https://models.example.com/v1"))
                    .labelsHidden()
                    .accessibilityLabel(Text(label))
                    .accessibilityIdentifier("settings.coordinator.provider.url")
                    #if os(iOS)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .focused($focused, equals: .url)
                    .submitLabel(.done)
                    .onSubmit { focused = nil }
                if !configuration.baseURL.isEmpty && configuration.chatURL == nil {
                    Text(LocalizedStringResource("coordinator.provider.urlError", defaultValue: "Use HTTPS or a local network address. Leave out credentials, queries and fragments.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.caption).foregroundStyle(AppColors.warning)
                } else {
                    Text(LocalizedStringResource("coordinator.provider.urlHint", defaultValue: "Conduck adds /v1/chat/completions if needed.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.caption).foregroundStyle(AppColors.textSecondary)
                }
                if EndpointURLPolicy.isAdmittedPlainHTTPURLString(configuration.baseURL) {
                    Text(LocalizedStringResource("coordinator.provider.httpWarning", defaultValue: "Unencrypted. Anyone on this network can read requests and any API key you send.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.caption).foregroundStyle(AppColors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .settingsCardPassiveRow()
            CoordinatorSwitch(
                title: LocalizedStringResource("settings.stt.custom.auth.requiresKey.label", defaultValue: "Requires an API key", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                enabled: Binding(get: { draft.auth == .bearer }, set: {
                    draft.auth = $0 ? .bearer : .none
                    if !$0 { pendingKey = "" }
                })
            )
            .accessibilityIdentifier("settings.coordinator.provider.requiresKey")
            if draft.auth == .bearer {
                Button {
                    focused = nil
                    showingSecret = true
                } label: {
                    HStack {
                        Text(LocalizedStringResource("settings.stt.custom.key.label", defaultValue: "API key", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .foregroundStyle(AppColors.textPrimary)
                        Spacer()
                        if !pendingKey.isEmpty {
                            Text(LocalizedStringResource("settings.secret.entered", defaultValue: "Entered", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                                .font(.caption).foregroundStyle(AppColors.success)
                        } else if keepsKey {
                            Text(verbatim: "••••••••").foregroundStyle(AppColors.textSecondary)
                        } else {
                            Text(LocalizedStringResource("settings.secret.notSet", defaultValue: "Set", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                                .foregroundStyle(AppColors.brandAmber)
                        }
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(AppColors.textTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .settingsCardRowButton()
                .disabled(configuration.chatURL == nil)
                .accessibilityIdentifier("settings.coordinator.provider.key")
            }
        } header: {
            Text(LocalizedStringResource("settings.voice.section.connection", defaultValue: "Connection", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        } footer: {
            Text(draft.auth == .bearer
                ? LocalizedStringResource("settings.stt.custom.auth.requiresKey.helper", defaultValue: "Turn off only if your local server works without a key.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                : LocalizedStringResource("settings.stt.custom.auth.keyless.helper", defaultValue: "Conduck sends no API key or Authorization header.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }

    private var modelSection: some View {
        let label = LocalizedStringResource("settings.remoteAgent.model.header", defaultValue: "Model", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        return Section {
            VStack(alignment: .leading, spacing: 8) {
                if draft.provider == .decisions {
                    RecommendedModelLine(model: "Gemini Decision 2")
                }
                TextField("", text: $draft.model, prompt: Text(LocalizedStringResource("coordinator.provider.modelPlaceholder", defaultValue: "Enter a model ID", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
                    .labelsHidden()
                    .accessibilityLabel(Text(label))
                    .accessibilityIdentifier("settings.coordinator.provider.model")
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .focused($focused, equals: .model)
                    .submitLabel(.done)
                    .onSubmit { focused = nil }
                if draft.provider != .custom {
                    if requestedCatalog || hostedReady == true {
                        CoordinatorModelSuggestions(provider: draft.provider, selection: $draft.model)
                            .id(draft.provider)
                    } else if hostedReady == false {
                        Button(LocalizedStringResource("coordinator.provider.load", defaultValue: "Load models from OpenRouter", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) { requestedCatalog = true }
                            .buttonStyle(.bordered)
                    }
                }
            }
            .settingsCardPassiveRow()
        } header: {
            Text(label)
        }
    }

    private var resetSection: some View {
        Section {
            Button {
                focused = nil
                select(.decisions)
                draft = CoordinatorConfiguration()
            } label: {
                Label(LocalizedStringResource("coordinator.provider.restore", defaultValue: "Restore Gemini Decision 2", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), systemImage: "arrow.counterclockwise")
                    .foregroundStyle(AppColors.brandAmber)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .settingsCardRowButton()
            .accessibilityIdentifier("settings.coordinator.provider.restore")
        }
    }
}

// The same editable model ID, independent filter and horizontal suggestions
// as Personal AI. Discovery failures never prevent manual entry.
private struct CoordinatorModelSuggestions: View {
    let provider: CoordinatorProvider
    @Binding var selection: String
    @State private var models: [CoordinatorModelCatalog.Entry] = []
    @State private var filter = ""
    @State private var loading = true
    @State private var attempt = 0
    @FocusState private var filtering: Bool

    private var visible: [CoordinatorModelCatalog.Entry] {
        let term = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return models }
        return models.filter {
            $0.id.localizedCaseInsensitiveContains(term) || $0.name.localizedCaseInsensitiveContains(term)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(LocalizedStringResource("settings.remoteAgent.model.suggestions.loading", defaultValue: "Loading models…", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
            } else if models.isEmpty {
                Text(LocalizedStringResource("coordinator.provider.unavailable", defaultValue: "Model list unavailable. You can still enter a model ID.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                Button(LocalizedStringResource("common.retry", defaultValue: "Try again", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) {
                    loading = true
                    attempt += 1
                }
                .buttonStyle(.bordered)
            } else {
                Text(LocalizedStringResource("settings.remoteAgent.model.suggestions.header", defaultValue: "Available models", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .font(.caption.weight(.semibold))
                if models.count > 12 {
                    let hint = LocalizedStringResource("settings.remoteAgent.model.suggestions.filter.placeholder", defaultValue: "Filter models", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                    TextField("", text: $filter, prompt: Text(hint).foregroundStyle(AppColors.textSecondary))
                        .font(.body)
                        .foregroundStyle(AppColors.textPrimary)
                        .labelsHidden()
                        .accessibilityLabel(Text(hint))
                        .accessibilityIdentifier("settings.coordinator.provider.filter")
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                        .focused($filtering)
                        .submitLabel(.done)
                        .onSubmit { filtering = false }
                }
                if visible.isEmpty {
                    Text(LocalizedStringResource("settings.remoteAgent.model.suggestions.noMatch", defaultValue: "No models match your filter.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 6) {
                            ForEach(visible) { model in
                                let selected = model.id == selection
                                Button {
                                    selection = model.id
                                    filtering = false
                                } label: {
                                    Text(verbatim: model.id)
                                        .lineLimit(1)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .foregroundStyle(selected ? AppColors.brandAmber : AppColors.textPrimary)
                                        .background(Capsule().fill(selected ? AppColors.brandAmber.opacity(0.13) : AppColors.backgroundSecondary))
                                        #if os(iOS)
                                        .frame(minHeight: 44)
                                        #endif
                                        .contentShape(Rectangle())
                                }
                                .pointerIconButton(shape: .capsule)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(AppColors.textSecondary)
        .task(id: attempt) {
            guard provider != .custom else { return }
            var entries = (try? await CoordinatorModelCatalog.models(for: provider)) ?? []
            guard !Task.isCancelled else { return }
            // Show the saved model first, then keep the strip stable as a
            // person explores other models or filters by display name.
            if let index = entries.firstIndex(where: { $0.id == selection }) {
                let selected = entries.remove(at: index)
                entries.insert(selected, at: 0)
            }
            models = entries
            loading = false
        }
    }
}
