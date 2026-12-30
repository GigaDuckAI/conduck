// SPDX-License-Identifier: Apache-2.0

// Conduck
// AppleSpeechTestSection.swift
//
// The "Try voice" section of the Apple provider detail (iOS + macOS): a live
// record → transcribe → show-the-transcript test, replacing the hollow "Test
// Connection → Connected" (an on-device, keyless provider is ALWAYS connected,
// so the only meaningful proof is to speak and see what Apple heard). It is the
// STT analogue of the TTS "Speak a sample" button, and it doubles as the A/B
// loop: switch engines above, re-record, feel the accuracy difference.
//
// All state lives in `SettingsViewModel.appleSpeechTester` (`AppleSpeechTester`),
// which records via the shared `AudioRecorder`, transcribes through
// `AppleSpeechRunner` with the EXPLICIT selected engine, and leaves behind no
// audio, transcript or retry — the clip it records is written to temp and
// `defer`-deleted on every path. The elapsed timer ticks inside the leaf
// `LiveRecordingStatusIndicator` (`TimelineView`), so the tester's observed
// `state` stays stable during a capture.
//
// `#if !os(watchOS)` — depends on the non-watch `appleSpeechTester`.

#if !os(watchOS)

import SwiftUI

struct AppleSpeechTestSection: View {
    @Bindable var viewModel: SettingsViewModel

    /// True when the CLAMPED active engine's model is installed and a test can run
    /// now — both engines (Standard included) must be ready, so the test honestly
    /// waits during a first-run "Preparing…" instead of firing into a cold model.
    private var canRecord: Bool {
        viewModel.appleTestCanRecord
    }

    /// Waiting helps only while the selected engine is preparing. A failed
    /// install already offers a retry in its row. An unsupported language
    /// needs a different choice, and a synced engine may need a download.
    private var setupHint: LocalizedStringResource? {
        let engine = viewModel.effectiveAppleEngine
        let state = engine == .dictation
            ? viewModel.appleStandardModelState
            : viewModel.appleModelStates[viewModel.appleTargetKey]
        switch state {
        case .failed(_, false):
            return LocalizedStringResource(
                "settings.voice.apple.test.chooseLanguage",
                defaultValue: "Choose another language in Voice → Speech-to-Text → Language hint.",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .notDownloaded where engine == .highQuality:
            return LocalizedStringResource(
                "settings.voice.apple.test.downloadModel",
                defaultValue: "Download the model under Higher accuracy to record a test.",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .notDownloaded, .downloading, nil:
            return LocalizedStringResource(
                "settings.voice.apple.test.needsModel",
                defaultValue: "Setting up voice for this language — try again in a moment.",
                locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .installed, .failed:
            return nil
        }
    }

    var body: some View {
        Section {
            content
                // A block of state with its own controls inside it — a record
                // button, a live timer beside a Stop, a transcript — never one
                // row-level action, so it takes the passive row: the inset the
                // macOS `SettingsCard` withholds and the row's height floor, and
                // deliberately no hover wash. No-op off macOS, where the grouped
                // `Form` supplies the identical inset.
                .settingsCardPassiveRow()
        } header: {
            Text(LocalizedStringResource("settings.voice.apple.test.header", defaultValue: "Try voice", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        } footer: {
            Text(LocalizedStringResource(
                "settings.voice.apple.test.footer",
                defaultValue: "Uses the engine selected above and your speech language. Your recording isn't saved."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.appleSpeechTester.state {
        case .idle:
            recordButton(label: LocalizedStringResource(
                "settings.voice.apple.test.record", defaultValue: "Record a test", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        case .recording(let startedAt):
            recordingControls(startedAt: startedAt)
        case .transcribing:
            TranscribingIndicator()
        case .result(let text, let engine):
            resultView(text: text, engine: engine)
        case .failed(let message):
            failedView(message: message)
        }
    }

    // MARK: - Record / Record again

    private func recordButton(label: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                Task {
                    await viewModel.appleSpeechTester.start(
                        engine: viewModel.effectiveAppleEngine,
                        language: viewModel.preferredLanguage
                    )
                }
            } label: {
                Label(label, systemImage: "mic")
                    .font(.subheadline.weight(.semibold))
                    .labelStyle(AccentGlyphActionLabelStyle())
            }
            .buttonStyle(.bordered)
            .disabled(!canRecord)

            if !canRecord, let setupHint {
                Text(setupHint)
                    .font(.caption)
                    .foregroundStyle(AppColors.textSecondary)
            }
        }
    }

    // MARK: - Recording (live timer + Stop)

    private func recordingControls(startedAt: Date) -> some View {
        HStack(alignment: .center, spacing: 12) {
            LiveRecordingStatusIndicator(startedAt: startedAt)
            Spacer()
            Button(role: .destructive) {
                Task { await viewModel.appleSpeechTester.stop() }
            } label: {
                Label(
                    LocalizedStringResource("settings.voice.apple.test.stop", defaultValue: "Stop", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle),
                    systemImage: "stop.fill"
                )
                .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Result

    private func resultView(text: String, engine: AppleOnDeviceEngineMode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(LocalizedStringResource(
                        "settings.voice.apple.test.heard", defaultValue: "Apple heard", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppColors.textTertiary)
                    Text(verbatim: "·")
                        .font(.caption)
                        .foregroundStyle(AppColors.textTertiary)
                    Text(engineCaption(engine))
                        .font(.caption)
                        .foregroundStyle(AppColors.textTertiary)
                }
                Text(verbatim: "“\(text)”")
                    .font(.body)
                    .foregroundStyle(AppColors.textPrimary)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
            }
            recordButton(label: LocalizedStringResource(
                "settings.voice.apple.test.recordAgain", defaultValue: "Record again", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }

    private func engineCaption(_ engine: AppleOnDeviceEngineMode) -> String {
        switch engine {
        case .dictation:
            return String(localized: LocalizedStringResource(
                "settings.voice.apple.test.via.standard", defaultValue: "via Standard", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        case .highQuality:
            return String(localized: LocalizedStringResource(
                "settings.voice.apple.test.via.highQuality", defaultValue: "via High quality", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }

    // MARK: - Failure

    private func failedView(message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(AppColors.error)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(AppColors.error)
                    .multilineTextAlignment(.leading)
            }
            recordButton(label: LocalizedStringResource(
                "settings.voice.apple.test.recordAgain", defaultValue: "Record again", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        }
    }
}

#endif // !os(watchOS)
