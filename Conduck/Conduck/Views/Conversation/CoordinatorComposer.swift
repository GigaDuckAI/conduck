// SPDX-License-Identifier: Apache-2.0

// Coordinator takes words only. The normal attachment composers have to know
// the recipient before staging files, so they cannot own this draft. Reuse
// their card, capture controls and transcription pipeline, with one recipient
// decision in the parent and no way to retry a recording into a direct chat.

import SwiftUI
#if os(iOS)
import UIKit
#endif

struct CoordinatorComposer: View {
    @Binding var draft: String
    let recorder: InAppAudioRecorder
    let isBusy: Bool
    let onSubmit: @MainActor () -> Void

    @Environment(\.workbenchDestinationIsActive) private var isActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var captureID: UUID?
    @State private var captureTask: Task<Void, Never>?
    @ScaledMetric(relativeTo: .body) private var slotHeight = Constants.composerCaptureSlotHeight
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var compact: Bool { !DeviceCapabilities.isiPad || sizeClass != .regular }
    private var diameter: CGFloat { 44 }
    #else
    private var compact: Bool { false }
    private var diameter: CGFloat { 32 }
    #endif

    private var hasDraft: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var phase: ComposerCapturePhase {
        switch recorder.state {
        case .idle: .idle
        case .recording: .recording
        case .preparingVoice: .preparingVoice
        case .processing: .processing
        case .error: .error
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            captureStatus
            if compact {
                HStack(alignment: .bottom, spacing: 8) {
                    field
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .background(AppColors.cardBackgroundElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    control(layout: .compact, withDraft: hasDraft)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    field
                    HStack(spacing: 10) {
                        Spacer(minLength: 8)
                        control(layout: .compact, withDraft: false)
                        control(layout: .regular, withDraft: hasDraft)
                    }
                }
                .composerCardChrome()
                .background(Color.clear.contentShape(Rectangle()).onTapGesture { focused = true }.accessibilityHidden(true))
                #if os(iOS)
                .composerReadableWidth()
                #endif
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        #if os(macOS)
        .composerReadableWidth()
        .onAppear { focused = isActive }
        #else
        .background(compact ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color.clear))
        #endif
        .appReviewBusy(isActive && (hasDraft || captureID != nil || recorder.state != .idle))
        .disabled(!isActive)
        .onChange(of: isActive) { _, active in if !active { endCapture() } }
        // A hardware abort can end the recording without a Stop result.
        .onChange(of: phase) { _, next in if next == .error { release() } }
        .onDisappear { endCapture() }
    }

    private var field: some View {
        let prompt = LocalizedStringResource("coordinator.composer.placeholder", defaultValue: "Message Coordinator",
                                             locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        return TextField(String(localized: prompt), text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.body)
            .lineLimit(1...(compact ? 6 : 12))
            .focused($focused)
            .accessibilityLabel(prompt)
            .accessibilityIdentifier("coordinator.draft")
            .disabled(isBusy)
            #if os(macOS)
            .onSubmit(submit)
            #endif
            .onKeyPress(keys: [.return]) { key in
                #if os(iOS)
                if !key.modifiers.contains(.command) {
                    draft += "\n"
                    return .handled
                }
                #else
                guard key.modifiers.contains(.command) else { return .ignored }
                #endif
                submit()
                return .handled
            }
    }

    private func submit() {
        guard isActive, !isBusy, hasDraft, captureID == nil, !recorder.isActivelyRecording,
              phase == .idle || phase == .error else { return }
        recorder.dismissError()
        onSubmit()
    }

    // The persistent mic on the wide card uses the same morph as the
    // compact trailing control with an empty field. Capture intent at render
    // time so a delayed tap cannot start a second recording or send a draft.
    private func control(layout: ComposerTrailingLayout, withDraft: Bool) -> some View {
        let rendered = phase
        let control = ComposerTrailingControlResolver.resolve(
            capture: rendered, hasDraft: withDraft, hasAttachments: false,
            isSubmitting: false, canStop: false,
            isSendDisabled: isBusy || captureID != nil,
            isMicDisabled: recorder.savesChatRetry || recorder.retryDestination != .chat
                || (rendered != .recording && (isBusy || captureID != nil)),
            layout: layout
        )
        let label: LocalizedStringResource
        switch control.glyph {
        case .send: label = LocalizedStringResource("composer.send", defaultValue: "Send", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .stop: label = LocalizedStringResource("composer.mic.stop", defaultValue: "Stop recording", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .working: label = LocalizedStringResource("voice.announce.transcribing", defaultValue: "Transcribing", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        case .mic: label = LocalizedStringResource("composer.mic.start", defaultValue: "Start recording", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)
        }
        let color: Color = switch control.tint {
        case .brand: AppColors.brandAmber
        case .error: AppColors.error
        case .inert: AppColors.disabled
        case .neutral: AppColors.textSecondary
        }
        let id = captureID
        return CaptureCircleButton(
            symbol: control.glyph.rawValue, fillColor: color, showsPulse: control.pulses,
            diameter: diameter, glyphSize: diameter == 32 ? 14 : 18,
            isDisabled: !control.isEnabled, accessibilityLabel: String(localized: label)
        ) {
            guard isActive, captureID == id, rendered == phase else { return }
            switch control.intent {
            case .send: submit()
            case .mic: toggleMic()
            default: break
            }
        }
    }

    @ViewBuilder private var captureStatus: some View {
        Group {
            switch recorder.state {
            case .idle: EmptyView()
            case .error(let error):
                Text(verbatim: Self.captureError(error))
                    .multilineTextAlignment(.center)
                    .font(.caption)
                    .foregroundStyle(AppColors.error)
            case .recording(let started):
                LiveRecordingStatusIndicator(startedAt: started)
                    .frame(maxWidth: .infinity, minHeight: slotHeight)
            case .processing, .preparingVoice:
                HStack(spacing: 12) {
                    if case .preparingVoice(let progress) = recorder.state {
                        PreparingVoiceIndicator(progress: progress)
                    } else {
                        TranscribingIndicator()
                    }
                    Button { recorder.cancelProcessing() } label: {
                        Text(LocalizedStringResource("recording.transcribing.cancel", defaultValue: "Cancel", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, minHeight: slotHeight)
            }
        }
        .animation(reduceMotion ? nil : ComposerMotion.landingSpring, value: phase)
    }

    /// The ordinary retryable transport errors explicitly promise a saved
    /// recording. Coordinator's recorder has no such queue.
    static func captureError(_ error: AppError) -> String {
        switch error {
        case .persistentNetworkFailure, .sttServerError, .sttProviderUnreachable:
            return String(localized: "coordinator.composer.unsaved", defaultValue: "Voice transcription is unavailable. This recording wasn’t saved. Please record again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        default: return error.descriptionWithRecovery()
        }
    }

    private func toggleMic() {
        switch recorder.state {
        case .idle, .error:
            guard !isBusy, captureID == nil, recorder.retryDestination == .chat, !recorder.savesChatRetry else { return }
            recorder.dismissError()
            let id = UUID()
            captureID = id
            recorder.onAutoStopResult = { finish($0, id: id) }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
            captureTask = Task {
                guard captureID == id, !Task.isCancelled else { return }
                await recorder.startRecording()
                guard captureID == id, !Task.isCancelled else {
                    if recorder.isActivelyRecording { recorder.cancelRecording() }
                    return
                }
                if case .recording = recorder.state {
                    captureTask = nil
                    AccessibilityAnnouncer.announce(LocalizedStringResource("voice.announce.recordingStarted", defaultValue: "Recording started", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                } else {
                    release()
                }
            }
        case .recording:
            guard let id = captureID, captureTask == nil else { return }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            #endif
            AccessibilityAnnouncer.announce(LocalizedStringResource("voice.announce.transcribing", defaultValue: "Transcribing", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            captureTask = Task {
                guard captureID == id, !Task.isCancelled, case .recording = recorder.state else { return }
                finish(await recorder.stopAndUpload(), id: id)
            }
        case .preparingVoice, .processing: break
        }
    }

    private func finish(_ result: Result<String, AppError>, id: UUID) {
        guard captureID == id else { return }
        release()
        guard case .success(let text) = result else { return }
        withAnimation(ComposerMotion.landing) { draft = appendingTranscript(text, to: draft) }
    }

    private func release() {
        captureID = nil
        captureTask = nil
        recorder.onAutoStopResult = nil
    }

    private func endCapture() {
        focused = false
        guard captureID != nil else { return }
        captureTask?.cancel()
        release()
        if recorder.isActivelyRecording { recorder.cancelRecording() }
        recorder.cancelProcessing()
    }
}
