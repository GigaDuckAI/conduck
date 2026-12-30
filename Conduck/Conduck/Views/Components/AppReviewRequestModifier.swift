// SPDX-License-Identifier: Apache-2.0

// Only a completed foreground task can start a quiet interval. Descendants
// publish their busy state and report completions to this window's session.
// Watch, CarPlay and the menu-bar popover never mount this host.

import SwiftUI
import StoreKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct AppReviewBusyPreference: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

extension View {
    /// Combine with descendants instead of replacing their busy reading.
    func appReviewBusy(_ busy: Bool) -> some View {
        transformPreference(AppReviewBusyPreference.self) { $0 = $0 || busy }
    }

    func requestAppReviewAfterActiveDays(anchor: SharePresentationAnchor) -> some View {
        modifier(AppReviewRequestModifier(anchor: anchor))
    }
}

@MainActor
private struct AppReviewRequestModifier: ViewModifier {
    let anchor: SharePresentationAnchor
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appearsActive) private var appearsActive
    @State private var busy = false
    @State private var session = AppReviewSession()
    #if os(macOS)
    @State private var interactionMonitor: Any?
    #endif

    private var foreground: Bool { scenePhase == .active && appearsActive }

    private var enabled: Bool {
        #if DEBUG || CONDUCK_TESTING
        false
        #else
        Constants.appStoreID != nil
        #endif
    }

    func body(content: Content) -> some View {
        let opportunity = session.pending
        content
            .environment(session)
            .onPreferenceChange(AppReviewBusyPreference.self) { value in
                busy = value
                if value { session.cancel() }
            }
            .onChange(of: foreground, initial: true) { _, active in
                if active { beginForegroundVisit() }
                else { endForegroundVisit() }
            }
            .onDisappear { endForegroundVisit() }
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in session.cancel() })
            .onKeyPress { _ in
                session.cancel()
                return .ignored
            }
            .task(id: opportunity) {
                guard let opportunity else { return }
                do { try await Task.sleep(for: opportunity.milestone.quietPeriod) }
                catch { return }
                await session.requestIfQuiet(
                    opportunity, canPresent: { canPresent },
                    isProduction: { await AppReviewDistribution.isProduction() }
                ) {
                    // StoreKit never confirms display. Claim across windows
                    // immediately before calling it, including a manual handoff
                    // on another window during the quiet interval.
                    if AppReviewUsage.shared.claimRequest() { requestReview() }
                }
            }
    }

    private func beginForegroundVisit() {
        guard enabled else { return }
        AppReviewUsage.shared.recordActiveDay()
        session.beginVisit(eligible: AppReviewUsage.shared.isEligible)
        installInteractionMonitor()
    }

    private func endForegroundVisit() {
        session.endVisit()
        removeInteractionMonitor()
    }

    @Environment(\.requestReview) private var requestReview

    private var canPresent: Bool {
        foreground && !busy && AppReviewPresentation.isClear(anchor: anchor)
            && InFlightTurnRegistry.shared.liveCount == 0
            && !SpeechExclusivity.shared.isRecordingActive
    }

    private func installInteractionMonitor() {
        #if os(macOS)
        guard enabled, foreground, interactionMonitor == nil else { return }
        // Include trackpad momentum and keys consumed by native text views.
        // Pass every event through unchanged and stop observing on exit.
        interactionMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            guard let window = anchor.presentationView?.window,
                  event.window === window else { return event }
            session.cancel()
            return event
        }
        #endif
    }

    private func removeInteractionMonitor() {
        #if os(macOS)
        if let interactionMonitor { NSEvent.removeMonitor(interactionMonitor) }
        interactionMonitor = nil
        #endif
    }
}

@MainActor
private enum AppReviewDistribution {
    private static var production: Bool?

    static func isProduction() async -> Bool {
        if let production { return production }
        do {
            // Never refresh(): prompting for App Store authentication would
            // turn an optional rating request into a second interruption.
            let result = try await AppTransaction.shared
            guard !Task.isCancelled else { return false }
            if case .verified(let transaction) = result {
                production = transaction.environment == .production
            } else {
                production = false
            }
        } catch {
            // Cancellation belongs to this timer, not this installation. An
            // old cancelled read must not poison the cache for the next visit.
            guard !Task.isCancelled, !(error is CancellationError) else { return false }
            production = false
        }
        return production == true
    }
}

@MainActor
private enum AppReviewPresentation {
    static func isClear(anchor: SharePresentationAnchor) -> Bool {
        #if os(iOS)
        guard !CarPlayRecordingService.anySessionActive,
              UIApplication.shared.applicationState == .active,
              let hostWindow = anchor.presentationView?.window,
              hostWindow.isKeyWindow,
              hostWindow.windowScene?.activationState == .foregroundActive else { return false }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .filter { $0.windowLevel == .normal && !$0.isHidden }
        guard !windows.isEmpty else { return false }
        return windows.allSatisfy { window in
            guard let root = window.rootViewController else { return false }
            return !presentsAnything(root) && !hasTextInputResponder(window)
        }
        #elseif os(macOS)
        guard NSApplication.shared.isActive,
              let window = anchor.presentationView?.window,
              window === NSApplication.shared.keyWindow,
              window.isKeyWindow else { return false }
        return window.isVisible && window.attachedSheet == nil && window.sheetParent == nil
        #endif
    }

    #if os(iOS)
    private static func presentsAnything(_ controller: UIViewController) -> Bool {
        if controller.presentedViewController != nil { return true }
        return controller.children.contains { presentsAnything($0) }
    }

    private static func hasTextInputResponder(_ view: UIView) -> Bool {
        if view.isFirstResponder, view is any UITextInput { return true }
        return view.subviews.contains { hasTextInputResponder($0) }
    }
    #endif
}
