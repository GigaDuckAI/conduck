// SPDX-License-Identifier: Apache-2.0

// Conduck
// SharePresentationAnchor.swift
//
// Review requests need the window containing the visible chat. A background
// platform view supplies that identity without relying on a global window.
// A SwiftUI rebuild can briefly mount two views. The latest one attached to
// a window wins, and an ordinary redraw must never steal the anchor.

#if !os(watchOS)

import SwiftUI

#if os(iOS)
import UIKit
typealias SharePlatformView = UIView
#elseif os(macOS)
import AppKit
typealias SharePlatformView = NSView
#endif

/// The platform views one presenter may anchor to, in attachment order.
@MainActor
final class SharePresentationAnchor {
    private struct Registration {
        weak var view: SharePlatformView?
    }

    /// Oldest attachment first. Mounted-but-never-attached views sit here too,
    /// in mount order, so a surface whose window arrives later still promotes
    /// itself when it does.
    private var registrations: [Registration] = []

    init() {}

    /// Return nil until a host has actually entered a window.
    var presentationView: SharePlatformView? {
        registrations.reversed().compactMap(\.view).first { $0.window != nil }
    }

    /// A surface mounted its anchor. IDEMPOTENT, and deliberately not a
    /// promotion: SwiftUI calls the representable's update on every redraw of
    /// the surface, and a redraw is not an arrival.
    func register(_ view: SharePlatformView) {
        prune()
        guard !registrations.contains(where: { $0.view === view }) else { return }
        registrations.append(Registration(view: view))
    }

    /// The anchor's window changed. This — and only this — reorders the
    /// registry: a view that just entered a window becomes the newest, and a
    /// view that left one keeps its place but stops being eligible, so the
    /// surface underneath wins again without having to re-register.
    func viewDidMoveToWindow(_ view: SharePlatformView) {
        prune()
        guard view.window != nil else {
            register(view)
            return
        }
        registrations.removeAll { $0.view === view }
        registrations.append(Registration(view: view))
    }

    /// Drop entries whose view is gone, so the list cannot grow across a
    /// lifetime of scene updates.
    private func prune() {
        registrations.removeAll { $0.view == nil }
    }
}

/// The anchor itself. A subclass rather than a bare view because window
/// attachment is the registry's ordering event and only the view is told about
/// it — a representable's `updateUIView` fires on every redraw and cannot tell
/// an arrival from a refresh.
final class SharePresentationAnchorPlatformView: SharePlatformView {
    weak var anchor: SharePresentationAnchor?

    #if os(iOS)
    override func didMoveToWindow() {
        super.didMoveToWindow()
        anchor?.viewDidMoveToWindow(self)
    }
    #elseif os(macOS)
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        anchor?.viewDidMoveToWindow(self)
    }
    #endif
}

/// Installs one anchor view in the surface it modifies.
private struct SharePresentationAnchorView {
    let anchor: SharePresentationAnchor

    @MainActor
    fileprivate func makeAnchorView() -> SharePresentationAnchorPlatformView {
        let view = SharePresentationAnchorPlatformView(frame: .zero)
        view.anchor = anchor
        #if os(iOS)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        #endif
        anchor.register(view)
        return view
    }
}

#if os(iOS)
extension SharePresentationAnchorView: UIViewRepresentable {
    func makeUIView(context: Context) -> SharePresentationAnchorPlatformView {
        makeAnchorView()
    }

    /// Updates keep an anchor registered without changing its priority.
    func updateUIView(_ uiView: SharePresentationAnchorPlatformView, context: Context) {
        uiView.anchor = anchor
        anchor.register(uiView)
    }
}
#elseif os(macOS)
extension SharePresentationAnchorView: NSViewRepresentable {
    func makeNSView(context: Context) -> SharePresentationAnchorPlatformView {
        makeAnchorView()
    }

    func updateNSView(_ nsView: SharePresentationAnchorPlatformView, context: Context) {
        nsView.anchor = anchor
        anchor.register(nsView)
    }
}
#endif

extension View {
    /// Park a window anchor in this surface. It goes in the BACKGROUND so it
    /// takes the surface's own frame without changing the layout of anything
    /// drawn in front of it.
    func sharePresentationAnchor(_ anchor: SharePresentationAnchor) -> some View {
        background(
            SharePresentationAnchorView(anchor: anchor)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
    }
}

#endif
