// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// Shown when no user identity is available on the Watch.
/// The user needs to open Conduck on their iPhone to sync the identity.
///
/// If a recording was triggered (e.g. via the Action Button) before identity
/// arrived, this view surfaces a visible "Waiting for iPhone…" state so the
/// user knows the press was registered. The pending request is consumed by
/// `WatchNoteView.onAppear` once identity flips and the parent re-renders.
struct WatchSetupView: View {
    @State private var isChecking = false
    private let coordinator = WatchRecordingCoordinator.shared

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 8) {
                    Image("conduck-avatar")
                        .resizable()
                        .scaledToFit()
                        .frame(height: min(76, proxy.size.height * 0.37))
                        .clipShape(Circle())
                        .accessibilityHidden(true)

                    if coordinator.pendingStart {
                        Text("Waiting for iPhone to set up Conduck…")
                            .foregroundStyle(.orange)
                    } else {
                        Text("Open Conduck on iPhone to get started")
                            .foregroundStyle(AppColors.textSecondary)
                    }

                    // Reserve the indicator's place between periodic identity
                    // checks so the instructions stay still.
                    ProgressView()
                        .tint(.orange)
                        .scaleEffect(0.8)
                        .opacity(isChecking || coordinator.pendingStart ? 1 : 0)
                }
                .font(.body)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.center, for: .alignment)
            .scrollBounceBehavior(.basedOnSize)
        }
        .task {
            // Periodically check for identity arrival
            while !Task.isCancelled {
                isChecking = true
                if let _ = await WatchIdentityResolver.shared.getUserID() {
                    // Identity arrived — parent view will switch to the note UI
                    NotificationCenter.default.post(name: .watchIdentityDidChange, object: nil)
                    break
                }
                // Try real-time request from iPhone
                _ = await WatchIdentityResolver.shared.requestFromPhone()
                isChecking = false
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}
