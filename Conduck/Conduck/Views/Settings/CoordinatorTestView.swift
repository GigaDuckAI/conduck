// SPDX-License-Identifier: Apache-2.0

// A small editable test suite, separate from Main chat. Each example starts
// without history. Both the expected answer and the comparison stay local.

import SwiftUI

struct CoordinatorTestView: View {
    static var title: LocalizedStringResource {
        LocalizedStringResource("coordinator.test.title", defaultValue: "Test Coordinator", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
    }

    @State private var test: CoordinatorTestRun
    @State private var runTask: Task<Void, Never>?
    @FocusState private var editing: UUID?
    @Environment(\.dismiss) private var dismiss

    init(roster: CoordinatorRoster) {
        _test = State(initialValue: CoordinatorTestRun(roster: roster))
    }

    var body: some View {
        NavigationStack {
            PlatformSettingsForm {
                Section {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(test.roster.configuration.provider.title)
                            .font(.subheadline.weight(.semibold))
                        Text(verbatim: test.roster.configuration.displayModel)
                            .font(.footnote).foregroundStyle(AppColors.textSecondary)
                        Text(LocalizedStringResource("coordinator.test.about", defaultValue: "Edit the examples and choose the answers you expect. Only your routing provider receives the examples and gateway roles. Provider charges may apply.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                            .font(.footnote).foregroundStyle(AppColors.textSecondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
                    .settingsCardPassiveRow()
                    testButton
                    if let failure = test.failure {
                        Text(message(failure))
                            .font(.footnote)
                            .foregroundStyle(AppColors.brandAmber)
                            .fixedSize(horizontal: false, vertical: true)
                            .settingsCardPassiveRow()
                    }
                }
                Section {
                    ForEach($test.samples) { $sample in
                        example($sample)
                    }
                } header: {
                    Text(LocalizedStringResource("coordinator.test.examples", defaultValue: "Sample requests", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                } footer: {
                    Text(LocalizedStringResource("coordinator.test.hint", defaultValue: "Each example starts fresh. Conduck skips blank rows and never starts a chat from a test.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(AppColors.gradientStart)
            .navigationTitle(Text(Self.title))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(LocalizedStringResource("common.done", defaultValue: "Done", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)) { dismiss() }
                }
            }
        }
        .onDisappear {
            runTask?.cancel()
            runTask = nil
        }
        .tint(AppColors.brandAmber)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(width: 540, height: 610)
        #endif
    }

    private var testButton: some View {
        Button {
            guard runTask == nil else { return }
            editing = nil
            runTask = Task {
                await test.run()
                runTask = nil
            }
        } label: {
            HStack(spacing: 10) {
                if test.running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "play.fill").accessibilityHidden(true)
                }
                Text(test.running
                    ? LocalizedStringResource("coordinator.test.running", defaultValue: "Testing…", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                    : LocalizedStringResource("coordinator.test.run", defaultValue: "Run test", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                Spacer(minLength: 4)
                if !test.running, !test.results.isEmpty, test.failure == nil {
                    let matched = test.results.values.filter(\.matches).count
                    let count = test.results.count
                    Text(LocalizedStringResource("coordinator.test.summary", defaultValue: "\(matched) of \(count) matched", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppColors.textSecondary)
                }
            }
            .foregroundStyle(AppColors.brandAmber)
            .contentShape(Rectangle())
        }
        .settingsCardRowButton()
        .disabled(!test.canRun || test.failure == .changed)
        .accessibilityIdentifier("settings.coordinator.test.run")
    }

    private func destination(_ index: Int?) -> Text {
        if let index, test.roster.eligible.indices.contains(index) {
            return Text(verbatim: test.roster.eligible[index].name)
        }
        return Text(LocalizedStringResource("coordinator.test.ask", defaultValue: "Ask me", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
    }

    private func example(_ sample: Binding<CoordinatorTestRun.Sample>) -> some View {
        let id = sample.wrappedValue.id
        return VStack(alignment: .leading, spacing: 6) {
            TextField(LocalizedStringResource("coordinator.test.placeholder", defaultValue: "Enter a sample request", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle), text: sample.text, axis: .vertical)
                .textFieldStyle(.plain)
                .focused($editing, equals: id)
                .lineLimit(1...4)
                .disabled(test.running)
            HStack {
                Text(LocalizedStringResource("coordinator.test.expected", defaultValue: "Expected", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .foregroundStyle(AppColors.textSecondary)
                Spacer(minLength: 0)
                Picker(selection: sample.expected) {
                    ForEach(test.roster.eligible.indices, id: \.self) { index in
                        destination(index).tag(Optional(index))
                    }
                    destination(nil).tag(nil as Int?)
                } label: {
                    Text(LocalizedStringResource("coordinator.test.expected", defaultValue: "Expected", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .disabled(test.running)
            }
            .font(.subheadline)
            if let result = test.results[id] {
                Label {
                    HStack(spacing: 5) {
                        Text(result.matches
                            ? LocalizedStringResource("coordinator.test.result", defaultValue: "Matched", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
                            : LocalizedStringResource("coordinator.test.different", defaultValue: "Different result", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        Text(verbatim: "·").accessibilityHidden(true)
                        destination(result.destination)
                    }
                    .accessibilityElement(children: .combine)
                } icon: {
                    Image(systemName: result.matches ? "checkmark.circle.fill" : "exclamationmark.triangle")
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(result.matches ? AppColors.success : AppColors.brandAmber)
                .fixedSize(horizontal: false, vertical: true)
            } else if test.checking == id {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, 6)
        .settingsCardPassiveRow()
    }

    private func message(_ failure: CoordinatorTestRun.Failure) -> LocalizedStringResource {
        switch failure {
        case .changed: LocalizedStringResource("coordinator.test.changed", defaultValue: "Settings changed. Reopen the test to use your current setup.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .credentials: LocalizedStringResource("coordinator.test.auth", defaultValue: "Check the API key for your routing model.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .response: LocalizedStringResource("coordinator.test.response", defaultValue: "The model didn’t return a usable choice. Check its compatibility or choose another model.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .connection: LocalizedStringResource("coordinator.test.unavailable", defaultValue: "Couldn’t run the test. Check your connection, endpoint and model ID.", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }
}
