// SPDX-License-Identifier: Apache-2.0

// The two wrist recorders share the same controls. The label names the
// consequence of stopping: a chat asks the selected AI, while Work saves a
// private note. Keep the two buttons apart, with the timer between them.

import SwiftUI
import WatchKit

struct WatchCaptureControls: View {
    @Bindable var recordingService: WatchRecordingService
    let destinationName: String
    let destinationSpokenName: String
    let stopLabel: LocalizedStringResource
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            // The first line sits beside Cancel and below the system clock.
            // A wrapped name grows down into the space used by the ring.
            HStack(spacing: 0) {
                Spacer(minLength: 38)
                Text(destinationName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .multilineTextAlignment(.center)
                    .accessibilityLabel(
                        destinationSpokenName.isEmpty ? destinationName : destinationSpokenName
                    )
                    .accessibilityHidden(destinationName.isEmpty)
                Spacer(minLength: 0)
            }
            .padding(.top, 14)
            .frame(minHeight: 44, alignment: .top)

            if case .recording = recordingService.state {
                recordingStatus
                if recordingService.nearMaxDuration {
                    Text("1 min left")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .transition(.opacity)
                }

                // Stop is a separate action. A near miss on Cancel must
                // never send a recording.
                Button {
                    WKInterfaceDevice.current().play(.click)
                    recordingService.stopRecording()
                } label: {
                    Text(stopLabel)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            } else {
                Spacer(minLength: 0)
                ProgressView()
                    .tint(.orange)
                    .frame(width: 32, height: 32)
                Text("Starting…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) { cancelButton }
        // The pushed Work screen and the chat overlay reserve different
        // margins. Accept the full height on both, leaving room for the
        // clock above the title and the rounded corners below Stop.
        .padding(.top, 20)
        .padding(.bottom, 12)
        .frame(minHeight: 0, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .vertical)
        .animation(.easeInOut(duration: 0.2), value: recordingService.nearMaxDuration)
    }

    /// The status uses the space left by the destination, the warning and
    /// the actual button. At larger text sizes the same watch may need the
    /// inline indicator, especially during the last minute.
    private var recordingStatus: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 4) {
                Circle()
                    .strokeBorder(Color.orange.opacity(0.3), lineWidth: 4)
                    .overlay { Circle().fill(.red).frame(width: 22, height: 22) }
                    .frame(minHeight: 44, idealHeight: 44, maxHeight: 84)
                    .accessibilityHidden(true)
                timer
            }
            HStack(spacing: 6) {
                Image(systemName: "record.circle")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                timer
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var timer: some View {
        WatchRecordingIndicator(recordingService: recordingService, font: .title2)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var cancelButton: some View {
        Button {
            WKInterfaceDevice.current().play(.click)
            recordingService.cancelRecording()
            onCancel()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 30, height: 30)
                .background(Circle().fill(.white.opacity(0.15)))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Cancel"))
    }
}

/// Keep timer updates (10 Hz) confined to the readout in both recorders.
struct WatchRecordingIndicator: View {
    @Bindable var recordingService: WatchRecordingService
    let font: Font

    private var formattedTime: String {
        let minutes = Int(recordingService.recordingTime) / 60
        let seconds = Int(recordingService.recordingTime) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    var body: some View {
        Text(formattedTime)
            .font(font.monospacedDigit())
            .foregroundStyle(recordingService.nearMaxDuration ? .orange : .primary)
    }
}
