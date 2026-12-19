// SPDX-License-Identifier: Apache-2.0

// Shared Personal AI preference for the next turn on this device. The tip is
// in the header so tapping it never flips the switch, including on macOS where
// the whole row toggles. The iOS interruption warning stays visible when off.

import SwiftUI

struct StreamRepliesSettingsSection: View {
    private struct Gateway: Identifiable {
        let id: RemoteAgentRef
        let name: String
    }

    #if os(iOS)
    @State private var carPlaySpeech = SettingsManager.shared.carPlayStartSpeakingEarly
    #endif
    private let gateways: [Gateway]
    @State private var enabled = SettingsManager.shared.streamReplies
    @State private var overrides: [RemoteAgentRef: StreamRepliesOverride] = [:]
    @State private var expanded = false

    init(rows: [PersonalAIRow]) {
        // A custom name can match another gateway, including a built-in.
        // Number collisions in list order. Identity always follows the ref.
        var seen = Set<RemoteAgentRef>()
        let configured = rows.filter { $0.configured && seen.insert($0.ref).inserted }
        func key(_ row: PersonalAIRow) -> String {
            row.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let groups = Dictionary(grouping: configured, by: key)
        var positions = [String: Int]()
        gateways = configured.map { row in
            let name = key(row)
            guard (groups[name]?.count ?? 0) > 1 else {
                return Gateway(id: row.ref, name: row.displayName)
            }
            positions[name, default: 0] += 1
            return Gateway(id: row.ref, name: "\(row.displayName) · \(positions[name, default: 0])")
        }
    }

    private var selection: Binding<Bool> {
        Binding(get: { enabled }, set: { value in
            SettingsManager.shared.setStreamReplies(value)
            enabled = SettingsManager.shared.streamReplies
        })
    }

    var body: some View {
        section
            .onChange(of: gateways.map(\.id), initial: true) { reload() }
            .onReceive(NotificationCenter.default.publisher(for: .streamRepliesDidChange)) { _ in reload() }
    }

    private func reload() {
        #if os(iOS)
        carPlaySpeech = SettingsManager.shared.carPlayStartSpeakingEarly
        #endif
        enabled = SettingsManager.shared.streamReplies
        overrides = Dictionary(uniqueKeysWithValues: gateways.map {
            ($0.id, SettingsManager.shared.streamRepliesOverride(for: $0.id))
        })
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text(LocalizedStringResource(
                "settings.personalAI.streamReplies.header", defaultValue: "Chats and Work",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            InfoTipButton(tip: GatewayFieldTips.streamReplies)
                .accessibilityIdentifier("settings.personalAI.streamReplies.info")
        }
    }

    @ViewBuilder private var section: some View {
        #if os(macOS)
        SettingsCard {
            Button { selection.wrappedValue.toggle() } label: {
                HStack {
                    Text(GatewayFieldTips.streamReplies.title)
                        .foregroundStyle(AppColors.textPrimary)
                    Spacer()
                    Toggle(isOn: selection) { EmptyView() }
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(AppColors.brandAmber)
                        .allowsHitTesting(false)
                }
            }
            .settingsCardRowButton()
            .accessibilityRepresentation { toggle }
            if !gateways.isEmpty {
                Button {
                    withAnimation { expanded.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppColors.textTertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .accessibilityHidden(true)
                        disclosureLabel
                        Spacer()
                    }
                }
                .settingsCardRowButton()
                .accessibilityHint(expanded ? Text("Collapse") : Text("Expand"))
                .accessibilityIdentifier("settings.personalAI.streamReplies.byGateway")
                if expanded { gatewayRows }
            }
        } header: {
            header
        }
        #else
        Section {
            toggle
            if !gateways.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    // Keep the warning above even a long list of servers.
                    warning
                        .font(.footnote)
                        .foregroundStyle(AppColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    gatewayRows
                } label: {
                    disclosureLabel
                        .accessibilityIdentifier("settings.personalAI.streamReplies.byGateway")
                }
            }
        } header: {
            header
        } footer: {
            if !expanded || gateways.isEmpty { warning }
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            Section {
                Toggle(isOn: Binding(get: { carPlaySpeech }, set: {
                    SettingsManager.shared.carPlayStartSpeakingEarly = $0
                    carPlaySpeech = $0
                })) {
                    Text(GatewayFieldTips.earlySpeech)
                }
                .tint(AppColors.brandAmber)
                .accessibilityIdentifier("settings.carPlay.earlySpeech")
            } header: {
                Text(verbatim: "CarPlay")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringResource(
                        "settings.carPlay.earlySpeech.help",
                        defaultValue: "Hear the first sentence while your AI continues. Switching to Maps stops speech and can interrupt the reply.",
                        locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    if overrides.values.contains(.alwaysComplete) {
                        Text(GatewayFieldTips.completeRepliesOnly)
                    }
                }
            }
        }
        #endif
    }

    private var toggle: some View {
        Toggle(isOn: selection) { Text(GatewayFieldTips.streamReplies.title) }
            .tint(AppColors.brandAmber)
            .accessibilityIdentifier("settings.personalAI.streamReplies")
    }

    private var disclosureLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringResource(
                "settings.personalAI.streamReplies.byGateway", defaultValue: "By gateway",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .foregroundStyle(AppColors.textPrimary)
            if overrides.values.contains(where: { $0 != .useDeviceDefault }) {
                Text(LocalizedStringResource(
                    "settings.personalAI.streamReplies.customized", defaultValue: "Custom settings",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    .font(.caption)
                    .foregroundStyle(AppColors.textSecondary)
            }
        }
    }

    private var gatewayRows: some View {
        ForEach(gateways) { gateway in
            let binding = Binding(
                get: { overrides[gateway.id] ?? .useDeviceDefault },
                set: { SettingsManager.shared.setStreamRepliesOverride($0, for: gateway.id) }
            )
            let picker = Picker(selection: binding) {
                ForEach(StreamRepliesOverride.allCases, id: \.self) { option in
                    Text(title(for: option)).tag(option)
                }
            } label: {
                Text(verbatim: gateway.name)
            }
            #if os(macOS)
            HStack {
                Text(verbatim: gateway.name)
                    .foregroundStyle(AppColors.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .accessibilityHidden(true)
                Spacer(minLength: 8)
                picker
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    .tint(AppColors.brandAmber)
                    .accessibilityLabel(Text(verbatim: gateway.name))
                    .accessibilityIdentifier("settings.personalAI.streamReplies.gateway.\(gateway.id.rawString)")
            }
            .settingsCardPassiveRow()
            #else
            let value = Text(title(for: binding.wrappedValue))
            Menu {
                picker.labelsHidden()
            } label: {
                let name = Text(verbatim: gateway.name)
                    .foregroundStyle(AppColors.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                let choice = HStack(spacing: 6) {
                    value
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(AppColors.brandAmber)
                ViewThatFits(in: .horizontal) {
                    HStack {
                        name
                        Spacer()
                        choice
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        name
                        choice
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: gateway.name))
            .accessibilityValue(value)
            .accessibilityHint(warning)
            .accessibilityIdentifier("settings.personalAI.streamReplies.gateway.\(gateway.id.rawString)")
            #endif
        }
    }

    #if os(iOS)
    private var warning: Text {
        Text(LocalizedStringResource(
            "settings.personalAI.streamReplies.warning",
            defaultValue: "Switching apps or locking the screen can interrupt a live reply.",
            locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
    }
    #endif

    private func title(for option: StreamRepliesOverride) -> LocalizedStringResource {
        switch option {
        case .useDeviceDefault where enabled:
            LocalizedStringResource(
                "settings.personalAI.streamReplies.defaultOn", defaultValue: "Default (on)",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .useDeviceDefault:
            LocalizedStringResource(
                "settings.personalAI.streamReplies.defaultOff", defaultValue: "Default (off)",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .alwaysStream:
            LocalizedStringResource(
                "settings.personalAI.streamReplies.alwaysStream", defaultValue: "Always stream",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .alwaysComplete:
            LocalizedStringResource(
                "settings.personalAI.streamReplies.alwaysComplete", defaultValue: "Complete replies only",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
    }
}
