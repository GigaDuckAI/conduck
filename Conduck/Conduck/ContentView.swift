// SPDX-License-Identifier: Apache-2.0

//
//  ContentView.swift
//  Conduck
//
//  The iOS home IS the conversation thread (entry 2). Backed by
//  the persistent `ConversationStore` via `ConversationDetailViewModel` over
//  the active/visible conversation. The transient `TransientMessageRecord`
//  stub is removed; rows are persistent `MessageRecord` snapshots.
//
//  In-flight UX (the priority polish):
//    - optimistic user bubble inserted the instant STT completes
//    - borderless "{Backend} is answering…" indicator + subtle elapsed timer
//      (TimelineView) that appears after ~3s
//    - cancellation via the composer's neutral Stop morph (no inline Cancel)
//    - smart scroll: auto-scroll only when pinned to the bottom, else a
//      floating "↓ New reply below" badge that snaps to bottom on tap
//
//  In-app mic (entry 2): `InAppAudioRecorder` capture → on STT success, the
//  user turn is appended to the VISIBLE conversation (bypassing the headless
//  TTL pointer) and the converse hop fires on the background session.
//
//  Notification deep-link: a reply notification tap foregrounds the app and
//  opens the target conversation thread (local fetch by conversationID).
//
//  Coordinator has its own draft and timeline. Switching to it leaves the
//  direct chat parked, including its text. A direct gateway picked from the
//  menu starts a separate chat. Only Clone & continue copies any history.
//
//  Pending-retry surface: `PendingRetryCard` lives above the thread. It speaks
//  for the whole queue, not one recording: Retry RESERVES the newest waiting
//  capture (`claimNext`), finishes exactly that one, and re-reads the count —
//  so a card still standing afterwards is saying "there is another", not "that
//  failed". Every outcome that leaves the capture waiting hands the reservation
//  straight back, because the menu bar and a Shortcut host reach the same queue
//  and a lease nobody released is ten minutes a recording cannot be retried.
//  The reservation is EXTENDED while the provider is working and CHECKED before
//  anything irreversible: the words are handed on, the notice is cancelled and
//  success is painted only after the store confirms this surface still holds
//  the capture, because a reservation that lapsed mid-transcription can have
//  been taken over by a surface that already sent the same words.
//

import OSLog
import SwiftUI
import UserNotifications
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// MARK: - ContentView (conversation thread shell)

/// Retry belongs to the thread visible at the tap. Only an empty chat
/// follows the gateway picker, which can change during transcription.
struct PendingRetryChatTarget: Equatable {
    let conversationID: UUID?
    let newChatGateway: RemoteAgentRef?

    init(conversationID: UUID?, picker: RemoteAgentRef) {
        self.conversationID = conversationID
        self.newChatGateway = conversationID == nil ? picker : nil
    }

    func snapshot(settings: SettingsManager = .shared, store: ConversationStore = .shared) async
        -> SettingsManager.RemoteAgentSnapshot? {
        if let newChatGateway {
            return await settings.remoteAgentSnapshot(for: newChatGateway)
        }
        guard let conversationID,
              let record = try? await store.fetchConversation(id: conversationID) else {
            return nil
        }
        return await settings.remoteAgentSnapshot(forConversationBackend: record.backend)
    }
}

struct ContentView: View {
    @Environment(\.workbenchDestinationIsActive) private var workbenchDestinationIsActive

    /// FACTS ONLY. The one thing this surface logs is whether a store write it
    /// deliberately does not fail on succeeded — never a transcript, never an
    /// id, never a file name.
    private static let log = Logger(
        subsystem: Constants.identityNamespace, category: "WorkVoiceRetry"
    )

    @State private var currentConversationID: UUID?
    @State private var coordinatorNavigation = CoordinatorNavigation()
    /// The detail VM bound to the visible conversation. Owned here so the mic
    /// footer and the on-screen thread share ONE in-flight state machine
    /// (otherwise the thinking indicator + Cancel wouldn't reflect the turn
    /// the mic just fired). Recreated whenever `currentConversationID` changes.
    @State private var detailVM: ConversationDetailViewModel?
    @State private var hasPendingRetry: Bool = false
    /// How many captures are waiting for a PERSON, the one the card's Retry
    /// would take included. The card speaks for a QUEUE — Retry finishes one and
    /// whatever is behind it keeps the card up — so the count is what stops a
    /// card that is still there after a successful retry from reading as a
    /// failure.
    ///
    /// `waitingCount()` rather than `pendingCount()`: an ordinary capture parks
    /// its recording and holds its own reservation for the whole of its
    /// transcription, so the queue-depth reading would raise this card through
    /// every successful recording somebody makes. Nothing is waiting for a
    /// person while its own lane is still working on it — and the moment that
    /// lane dies without releasing, the reservation lapses and the capture
    /// counts again, which is the state this card exists to show. Metadata-only:
    /// no recording is read.
    @State private var pendingRetryCount: Int = 0
    /// The `AppError.errorCode` that armed the pending retry, mirrored from the
    /// store alongside `hasPendingRetry` so the retry card's Troubleshoot
    /// affordance can build its `DiagnosticsFocus`. nil = no code (a plain notice
    /// or nothing pending) → no button.
    @State private var pendingRetryErrorCode: Int? = nil
    /// Whether the failure the retry card is currently reporting can be retried
    /// at all (`AppError.isRetryable`). Written by every failed Retry MADE HERE,
    /// so a terminal verdict — a certificate this device refuses, a rejected key
    /// — withdraws the button instead of leaving one that can only reach the
    /// same refusal again. Restored on every `refreshPendingRetryState()`, so a
    /// server-side fix brings it back. Never seeded from the store's arming
    /// code: that code answers for the newest capture alone, and gating on it
    /// withheld Retry from every recording queued behind a terminal one.
    @State private var pendingRetryIsRetryable: Bool = true
    /// The reservation the Discard confirmation is about, taken when the button
    /// is tapped and held until the question is answered.
    ///
    /// Reserving BEFORE asking is what binds the dialog to one exact capture:
    /// the queue is offered newest-unreserved-first, so a discard that selected
    /// at confirmation time could delete a different recording than the one the
    /// person was looking at when they tapped — and would delete one silently
    /// while another surface held the newest.
    @State private var pendingRetryDiscard: PendingRetryClaim? = nil
    /// Raised only once `pendingRetryDiscard` holds a reservation.
    @State private var confirmingPendingRetryDiscard: Bool = false
    /// A queue change that arrived while this surface owned the queue.
    ///
    /// `handlePendingRetryQueueChange` steps aside for two states, and the
    /// announcement is a one-shot: nothing re-posts it when the state that
    /// skipped it ends. So the change is REMEMBERED here and consumed on the way
    /// out — otherwise a recording CarPlay parked while a discard confirmation
    /// stood was invisible until the next lifecycle hop, which is the exact
    /// blindness the observer was added to close.
    @State private var pendingRetryQueueChangeMissed: Bool = false

    /// True when minting the first conversation failed at send time (rare
    /// Core Data write error) — drives the explanatory alert; the draft text
    /// is restored by `sendTurn` before this flips.
    @State private var showSendFailedAlert = false
    @State private var isRetrying: Bool = false
    @State private var retryErrorMessage: String? = nil
    @State private var retryShowsStandaloneNotice = false
    @State private var retryRestoreFailed = false
    @State private var recorder = InAppAudioRecorder()
    @State private var composerDraft: String = ""
    /// Contextual recovery offered after a GENUINE voice hard failure (language
    /// unsupported on-device / model self-heal couldn't complete). nil = no
    /// recovery on screen. The missing-model case no longer reaches here — it
    /// self-heals upstream in `InAppAudioRecorder` — so this is the user-tapped
    /// forward path for the residual hard failures (never an automatic teleport).
    @State private var voiceRecovery: VoiceRecoveryOption? = nil
    #if os(iOS)
    /// Both widths use the same direct composer state. Resizing an iPad
    /// can't detach the routing lock from the files that acquired it.
    @State private var attachmentCoordinator = ComposerAttachmentCoordinator()
    #endif
    /// STABLE Settings VM owned for the host's lifetime — reused by the Settings
    /// sheet AND the composer's file-transfer setup sheet, so a sheet open doesn't
    /// re-trigger a full settings load + leak an un-retained observer each time.
    @State private var settingsVM = SettingsViewModel()
    /// Single source of truth for the iOS Settings presentation: when non-nil the
    /// sheet (iPhone) / full-screen cover (iPad) is open, on the optional category.
    /// Driven via `.sheet(item:)` / `.fullScreenCover(item:)` so the category is
    /// delivered to the destination AT PRESENT TIME.
    ///
    /// Was a `showingSettings: Bool` + `settingsInitialCategory` pair, which RACED:
    /// setting both in one tick, `.sheet(isPresented:)` read the category from the
    /// pre-update view snapshot, so the FIRST open after launch ignored the
    /// deep-link and landed on the root list (it only honored the category on the
    /// SECOND open, once the body had re-rendered). `item`-based presentation
    /// passes the value at present time, removing the race. iOS-only: `SettingsView`
    /// (and its `.Category`) is `#if os(iOS)`; macOS uses `MainWindowView`.
    #if os(iOS)
    struct SettingsRoute: Identifiable {
        let id = UUID()
        let category: SettingsView.Category?
        /// When true, the Settings container auto-opens the guided-setup cover on
        /// appear (once state has hydrated + only if unconfigured) — the "Connect
        /// Personal AI" empty-state/locked-composer deep-link. Ordinary Settings
        /// deep-links leave this false.
        var autoOpenGuidedSetup: Bool = false
    }
    @State private var settingsRoute: SettingsRoute? = nil
    #endif

    /// Set for exactly ONE Settings dismissal: the one `handleDeepLink` causes
    /// when a tapped reply notification tears the surface down to show a thread.
    ///
    /// `handleSettingsDismiss()` collects a deferred gateway fix route on every
    /// dismissal, which is what makes that collection total. But a route describes
    /// a STATE ("your default needs setup"), not an appointment, while the deep
    /// link is a fresh, explicit request for specific content — so on that one
    /// dismissal the route must not be cashed in, or Settings re-presents on top
    /// of the thread the user just asked for. The route is SKIPPED, never spent,
    /// and lands on the next ordinary Done or the next `.openGatewayFixRoute` post.
    ///
    /// A one-shot marker rather than a second collection site, so totality
    /// survives: any dismissal that does not set it still collects by default.
    /// `MainWindowView.settingsClosedForConversationAction` is the macOS twin.
    /// Declared outside the iOS-only block so `handleSettingsDismiss` needs no
    /// platform fork; nothing sets it on macOS, where this view is not the root.
    @State private var settingsClosedForConversationAction = false

    @State private var showingList: Bool = false
    /// Set by the conversation-list's bottom "Settings" row: the list sheet
    /// dismisses first, then its `onDismiss` presents Settings (two sheets can't
    /// be stacked from one presenter, so defer rather than open inline).
    @State private var pendingShowSettingsFromList = false
    @State private var isRemoteAgentConfigured: Bool = false
    /// Host-state empty-mascot pose. Drawn once at `@State` creation (NOT in
    /// `.onAppear`, which SwiftUI re-fires) so it stays stable while typing /
    /// on navigation re-appear. This is a host view with no conversation VM.
    @State private var hostMascot = MascotShuffleBag.next()
    /// Session-local (NOT persisted) gateway-picker selection for the NEXT new
    /// conversation. The persisted preference is the Settings *default*;
    /// this is purely the title-dropdown's transient choice. Seeded from the
    /// default whenever we enter an empty/new state; the picker then drives it,
    /// and `sendTurn`'s mint reads it. Falls back harmlessly to the default
    /// backend before the first seed.
    @State private var pickerSelectedRef: RemoteAgentRef = .builtin(Constants.remoteAgentDefaultBackendDefault)
    /// True once the user has picked a gateway BY HAND for the chat currently
    /// being composed. It makes that choice outrank the persisted Settings
    /// default in `refreshGatewayRoster()` until the chat is minted or the user
    /// starts another one — without it, a refresh still suspended from
    /// `startNewConversation()` resumes and silently reinstates the default,
    /// which is both a title flicker and a re-aim of the ref the next send seals.
    @State private var userPickedRefForNewChat = false
    /// The fully-configured gateway refs (token + url): built-ins first, then
    /// customs. The gateway picker renders IFF this has ≥2 entries AND the
    /// conversation is new/empty (`currentConversationID == nil`). Refreshed
    /// alongside `isRemoteAgentConfigured` / `backendTitle`.
    @State private var configuredRefs: [RemoteAgentRef] = []
    /// Cached custom roster, for resolving picker/ title labels without an
    /// actor hop inside `body`. Refreshed alongside `configuredRefs`.
    @State private var customGateways: [CustomGateway] = []
    @State private var didResolveInitialConversation = false
    /// True once the FIRST `refreshConfiguredFlag` has run. Gates the
    /// "synced from your other device" banner so it never fires on the launch
    /// load (an already-configured gateway is not a sync event) — only a later
    /// empty → non-empty transition (the skip-then-sync-arrives path) does.
    @State private var didCompleteInitialConfiguredLoad = false
    /// Drives the transient "synced from your other device" banner.
    @State private var showSyncedBanner = false
    /// The default-gateway statement for THIS device, recomputed from the same
    /// `newChatPickerSnapshot` turn the picker seed already takes — one actor turn,
    /// one answer, so the banner and the picker can never describe different
    /// rosters. nil = nothing honest to say.
    @State private var defaultGatewayNotice: DefaultGatewayNotice?
    /// The notice the user waved off THIS SESSION, keyed to what it was ABOUT
    /// (`.noDefaultChosen`) rather than to a bare Bool, so a later notice of a
    /// different kind still speaks up. Session-scoped on purpose: persisting a
    /// dismissal would need a storage key for a state that fixes itself the moment
    /// the user acts.
    @State private var dismissedGatewayNoticeKey: DefaultGatewayNotice.DismissalKey?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(iOS)
    @Environment(\.phoneWorkbenchRouter) private var phoneWorkbenchRouter
    /// Work's copy of the configured flag. This host is its canonical writer
    /// (`refreshConfiguredFlag()`); the read-back below covers a gateway saved
    /// through Work's OWN Settings presenter, which never dismisses through
    /// `handleSettingsDismiss()`.
    @Environment(\.workbenchGatewayAvailability) private var workbenchGatewayAvailability
    #endif
    /// The wide shell's model (iPad); the phone reaches the same router
    /// through `phoneWorkbenchRouter`. Read only for "Show in Work".
    @Environment(\.personalWorkbenchModel) private var personalWorkbenchModel
    /// The open thread's Work project standing — ONE instance for this host,
    /// outside the thread's `.id` boundary (see `ConversationProjectContext`).
    /// The iPad library borrows it rather than minting a second one.
    @State private var projectContext = ConversationProjectContext()

    var body: some View {
        #if os(iOS)
        // BOTH conditions, because `.regular` alone is not the same question. A
        // large iPhone (Plus/Max) reports a REGULAR horizontal size class in
        // landscape, and `ConversationLibraryView` is built for a genuine
        // two-column canvas: it opens a ~320pt conversation sidebar and hosts
        // compose in whichever COLUMN's bar is on screen. On a 956x440 phone
        // canvas the sidebar takes a third of the width, and the compose item
        // becomes conditional on the split view's column state — where
        // `phoneLayout` carries an unconditional one in its own nav bar. So the
        // split view is gated to the iPad idiom and every phone geometry,
        // portrait and landscape, stays on `phoneLayout`.
        if horizontalSizeClass == .regular && DeviceCapabilities.isiPad {
            // iPad — split layout as the root content.
            ConversationLibraryView(
                selectedConversationID: $currentConversationID,
                coordinatorNavigation: coordinatorNavigation,
                onOpenTask: showDirectConversation,
                onOpenCoordinator: openCoordinator,
                allowsOpeningCoordinator: canSwitchDestination,
                composerDraft: $composerDraft,
                attachmentCoordinator: attachmentCoordinator,
                recorder: recorder,
                projectContext: projectContext,
                onSendTurn: { dispatch, modality in
                    await sendTurn(
                        dispatch.text,
                        modality: modality,
                        attachments: dispatch.attachments,
                        expectedRef: dispatch.ref,
                        expectedFileLaneID: dispatch.fileLaneID,
                        expectedConversationID: dispatch.conversationID,
                        mintConversationID: dispatch.pendingConversationID
                    )
                },
                isRemoteAgentConfigured: isRemoteAgentConfigured,
                configuredRefs: configuredRefs,
                customGateways: customGateways,
                defaultGatewayNotice: visibleDefaultGatewayNotice,
                onOpenPersonalAIFromNotice: { openPersonalAIFromNotice() },
                onDismissDefaultGatewayNotice: { dismissDefaultGatewayNotice() },
                selectedRef: pickerSelectedRef,
                gatewayTitle: gatewayTitleControl,
                onStartNewConversation: {
                    // Same pair, same order, as this view's own
                    // `startNewConversation()`: the synchronous reset must land
                    // before the refresh task can observe the flag, or the re-seed
                    // takes its skip branch and the picker keeps the old pick.
                    userPickedRefForNewChat = false
                    didResolveInitialConversation = true
                    Task { await refreshGatewayRoster() }
                },
                onOpenSettings: { category in
                    settingsRoute = SettingsRoute(category: category)
                },
                onOpenGuidedSetup: { openGuidedSetupFromEmptyState() },
                settingsVM: settingsVM
            )
            // The same queue and actions as the phone, visible even while the
            // regular-width library owns the conversation columns.
            .safeAreaInset(edge: .top, spacing: 0) {
                pendingRetryCard
            }
            // iPad — full-screen two-column Settings (sidebar + detail) instead
            // of the accidental centered form sheet `.sheet` renders at the
            // regular size class. `.fullScreenCover` has no swipe-to-dismiss, so
            // the only exit is Done, which routes through IpadSettingsView's
            // dirty-editor discard guard (no `interactiveDismissDisabled` needed).
            .fullScreenCover(item: $settingsRoute, onDismiss: {
                Task { await handleSettingsDismiss() }
            }) { route in
                IpadSettingsView(
                    viewModel: settingsVM,
                    initialCategory: route.category,
                    autoOpenGuidedSetup: route.autoOpenGuidedSetup,
                    onDone: { settingsRoute = nil }
                )
                .id(route.id)   // fresh auto-open latch per presentation
            }
            .task { await initialLoad() }
            .projectContextRefresh(projectContext, conversationID: currentConversationID, sendError: detailVM?.sendError)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    Task { await refreshOnForeground() }
                    // Foreground is one of the moments the toolbar should
                    // re-state what it is showing (see the phone twin below). The `.task(id:)`
                    // that covers "surface appears / ref changed" for this branch
                    // lives in `ConversationLibraryView`, which owns the iPad
                    // title control — but the scene belongs to this host, so the
                    // foreground arm stays here. The monitor answers from the
                    // verdict it already has when that verdict is fresh AND was
                    // built from the same gateway config; a real absence, or a
                    // gateway the user edited, re-probes.
                    if let ref = presenceRef { GatewayPresenceMonitor.shared.observe(ref) }
                }
            }
            .onChange(of: currentConversationID) { _, newID in
                composerDraft = ""   // don't carry a half-typed draft into another thread
                clearComposerFeedback()   // stale voice error/recovery shouldn't follow a thread switch
                // A populated chat retires the old choice. A transition TO
                // nil may be the person's explicit pick of a fresh gateway.
                if newID != nil { userPickedRefForNewChat = false }
                // The nav title follows the VM this rebuilds — it is derived, so
                // no separate refresh hop can go stale or land out of order.
                syncDetailVM()
            }
            // iPad settings is a full-window cover — presenting it leaves the chat,
            // so clear the transient composer feedback before the cover dismisses.
            // (Bool watcher: SettingsRoute isn't Equatable.)
            .onChange(of: settingsRoute != nil) { _, presented in
                if presented { clearComposerFeedback() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openConversationDeepLink)) { note in
                handleDeepLink(note)
            }
            .onReceive(NotificationCenter.default.publisher(for: .settingsDidChangeRemotely)) { _ in
                Task { await refreshConfiguredFlag() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .coordinatorSettingsDidChange)) { _ in
                Task { await coordinatorNavigation.refresh() }
            }
            #if os(iOS)
            .onChange(of: workbenchGatewayAvailability?.canSendAnywhere) { _, canSend in
                // Cannot loop: the refresh writes the value it just read back.
                guard let canSend, canSend != isRemoteAgentConfigured else { return }
                Task { await refreshConfiguredFlag() }
            }
            #endif
            .onReceive(NotificationCenter.default.publisher(for: .openGatewayFixRoute)) { _ in
                consumeGatewayFixRoute()
            }
            .onReceive(
                NotificationCenter.default.publisher(for: PendingRetryStore.queueDidChangeNotification)
            ) { _ in
                handlePendingRetryQueueChange()
            }
            .onAppear { consumeGatewayFixRoute() }
        } else {
            phoneLayout
        }
        #else
        phoneLayout
        #endif
    }

    // MARK: - Gateway picker (title dropdown)

    /// The original direct picker can change only an unbound draft.
    /// Coordinator's menu offers navigation to a fresh chat after binding.
    private var canPickBackend: Bool {
        configuredRefs.count >= 2
            && currentConversationID == nil
            && !attachmentGatewaySelectionLocked
    }

    /// macOS owns its composer in `MainWindowView`; only the iOS shell has
    /// this local coordinator. Keep the shared picker predicate buildable on
    /// both platforms while still locking iPhone gateway changes during staging.
    private var attachmentGatewaySelectionLocked: Bool {
        #if os(iOS)
        attachmentCoordinator.gatewaySelectionLocked
        #else
        false
        #endif
    }

    private var gatewayOptions: [GatewayPicker.Option] {
        configuredRefs.map {
            GatewayPicker.Option(ref: $0, name: RemoteAgentRefMetadata.displayName(for: $0, customs: customGateways))
        }
    }

    /// The selection and its actions have a single owner at both iPad widths.
    /// Check again in the actions in case an open menu outlived its composer.
    private var canSwitchDestination: Bool {
        guard !coordinatorNavigation.isLocked, !isRetrying, !confirmingPendingRetryDiscard,
              !recorder.isActivelyRecording else { return false }
        switch recorder.state {
        case .preparingVoice, .processing, .recording: return false
        case .idle, .error: break
        }
        #if os(iOS)
        return !attachmentCoordinator.gatewaySelectionLocked && !attachmentCoordinator.isPreparingAttachments
            && !attachmentCoordinator.showingPhotosPicker && attachmentCoordinator.pickerSelection.isEmpty
            && !attachmentCoordinator.showingFileImporter && !attachmentCoordinator.showingCamera
            && !attachmentCoordinator.showingCameraDeniedAlert
        #else
        return true
        #endif
    }

    private func openCoordinator(_ id: UUID) {
        guard workbenchDestinationIsActive, coordinatorNavigation.available, canSwitchDestination else { return }
        didResolveInitialConversation = true
        clearComposerFeedback()
        coordinatorNavigation.open(id)
    }

    private func chooseDirectGateway(_ ref: RemoteAgentRef) {
        guard workbenchDestinationIsActive, canSwitchDestination, configuredRefs.contains(ref) else { return }
        // Returning through the top menu must not erase a direct reply
        // typed before detouring through Coordinator.
        if coordinatorNavigation.isOpen, !composerDraft.isEmpty,
           currentConversationID != nil, detailVM?.conversationID == currentConversationID,
           detailVM?.boundRef == ref {
            coordinatorNavigation.leave()
            return
        }
        // A visible new-chat draft follows its picker. A draft hidden by
        // Coordinator can only be restored to the gateway it came from.
        if currentConversationID != nil || (coordinatorNavigation.isOpen && pickerSelectedRef != ref) {
            composerDraft = ""
            #if os(iOS)
            attachmentCoordinator.beginNewChatSession()
            #endif
        }
        didResolveInitialConversation = true
        if coordinatorNavigation.isOpen { coordinatorNavigation.leave() }
        currentConversationID = nil
        pickerSelectedRef = ref
        userPickedRefForNewChat = true
        clearComposerFeedback()
    }

    /// The nav-title display name, derived — never snapshotted. Inside a thread:
    /// the bound backend, via the VM (whose header is memo-seeded at mint and on
    /// warm, so it is right on frame one). Empty/new state: the picker selection,
    /// which is what the next send will bind to. No gateway configured at all:
    /// the app name, because there is no responder to name — "Personal AI" here
    /// was a placeholder backend name wearing a title's clothes.
    ///
    /// The `conversationID` guard matters twice: it keeps a thread switch from
    /// briefly rendering the OUTGOING VM's name, and during a first-turn mint —
    /// between `currentConversationID` moving and `syncDetailVM()` catching up —
    /// it falls through to the picked ref, which is the correct answer for that
    /// window rather than a stale one.
    private var backendTitle: String {
        if let vm = detailVM, vm.conversationID == currentConversationID {
            return vm.backendDisplayName
        }
        if !configuredRefs.isEmpty {
            return RemoteAgentRefMetadata.displayName(for: pickerSelectedRef, customs: customGateways)
        }
        return String(localized: LocalizedStringResource(
            "chat.title.unconfigured",
            defaultValue: "Conduck"
        , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
    }

    /// The ref whose presence the toolbar dot reports: inside a thread the bound
    /// gateway (ONLY while this device can still send on it), on the empty/new
    /// state the picker selection (ONLY while it is configured here). Everything
    /// else answers nil — and nil is what makes the dot DISAPPEAR rather than go
    /// red. A gateway the user has not connected is an offer, not an unfinished
    /// task (`docs/ai-context/spec.md`), so red may only ever mean "configured,
    /// and the probe failed" — never "not set up". A thread bound to a forgotten
    /// gateway therefore shows no dot at all; its recovery banner is the surface
    /// that speaks about it.
    ///
    /// Same `conversationID` guard as `backendTitle`, for the same two reasons: a
    /// thread switch must not briefly report the OUTGOING VM's gateway, and
    /// during a first-turn mint the picked ref is the right answer for the window.
    ///
    /// TWIN of `ConversationLibraryView.presenceRef` and
    /// `MainWindowView.presenceRef`. The three must not drift, the same way
    /// `refreshGatewayRoster()` and `refreshConfiguredBackends()` must not.
    private var presenceRef: RemoteAgentRef? {
        guard !coordinatorNavigation.isOpen else { return nil }
        if let vm = detailVM, vm.conversationID == currentConversationID {
            return vm.boundGatewayAvailable ? vm.boundRef : nil
        }
        return configuredRefs.contains(pickerSelectedRef) ? pickerSelectedRef : nil
    }

    /// The iPad detail has its own VM and presents its own clone sheet. The
    /// menu must point at that visible VM, never the phone counterpart.
    @ViewBuilder
    private func gatewayTitleControl(_ detail: ConversationDetailViewModel?) -> some View {
        let vm = detail?.conversationID == currentConversationID ? detail : nil
        let canClone = vm?.canSwitchGateway == true && vm?.hasTurns == true && vm?.boundGatewayAvailable == true
        if coordinatorNavigation.isOpen || coordinatorNavigation.available {
            CoordinatorGatewayMenu(
                navigation: coordinatorNavigation,
                options: gatewayOptions,
                selectedRef: presenceRef,
                onOpen: openCoordinator,
                onDirect: chooseDirectGateway,
                onClone: canClone && !coordinatorNavigation.isOpen ? {
                    guard workbenchDestinationIsActive, canSwitchDestination, !coordinatorNavigation.isOpen,
                          let vm, vm.conversationID == currentConversationID,
                          vm.canSwitchGateway, vm.hasTurns, vm.boundGatewayAvailable else { return }
                    vm.showingGatewaySheet = true
                } : nil,
                directTitle: coordinatorNavigation.isOpen ? nil : backendTitle
            )
            .disabled(!canSwitchDestination)
        } else if canPickBackend {
            GatewayPicker(options: gatewayOptions, selectedRef: pickerSelectedRef, onPick: chooseDirectGateway)
                .disabled(!canSwitchDestination)
                .accessibilityIdentifier("toolbar.gatewayPicker")
        } else if let vm, canClone {
            Button { vm.showingGatewaySheet = true } label: {
                HStack(spacing: 6) {
                    // Muted here for the same reason as the picker Menu above —
                    // the Button's own label would discard it.
                    GatewayPresenceDot(ref: presenceRef, standaloneAccessibility: false)
                    HStack(spacing: 4) {
                        Text(backendTitle)
                            .font(.headline)
                            .foregroundStyle(AppColors.textPrimary)
                        Image(systemName: "chevron.down")
                            .font(.caption2)
                            .foregroundStyle(AppColors.textSecondary)
                    }
                }
            }
            .accessibilityLabel(Text(LocalizedStringResource("conversations.switchGateway", defaultValue: "Clone & continue on another gateway", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
            .accessibilityIdentifier("toolbar.cloneGateway")
            .gatewayPresenceAccessibilityValue(for: presenceRef)   // the muted dot's state, as this element's value
        } else {
            // Wrapped so the static branch carries the dot too: the read-only
            // title is where a bound thread spends most of its life, and it is
            // the branch a single-gateway setup never leaves.
            HStack(spacing: 6) {
                GatewayPresenceDot(ref: presenceRef)
                Text(backendTitle)
                    .font(.headline)
                    .foregroundStyle(AppColors.textPrimary)
            }
        }
    }

    /// Both layouts operate on this host's one queue reservation and retry state.
    @ViewBuilder
    private var pendingRetryCard: some View {
        // This warning belongs to the retired capture, even if a different
        // recording is now waiting on the card. Never style it as a success.
        if retryRestoreFailed {
            Text(String(localized: "pendingRetry.card.saveFailed",
                        defaultValue: "Message not sent. If the recording is missing, record it again.",
                        bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                .font(.subheadline)
                .foregroundStyle(.red)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .task {
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    retryRestoreFailed = false
                }
        }
        if hasPendingRetry && coordinatorNavigation.isOpen {
            // Retry belongs to the ordinary capture path. Reveal its real
            // destination first, with no attempt to interpret or send audio.
            Button {
                guard workbenchDestinationIsActive, !coordinatorNavigation.isLocked else { return }
                coordinatorNavigation.leave()
            } label: {
                Label(LocalizedStringResource(
                    "coordinator.chat.savedRecording", defaultValue: "View saved recording",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle
                ), systemImage: "waveform")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppColors.textPrimary)
                .frame(minHeight: 44)
                .padding(.horizontal, 12)
                .background(AppColors.cardBackgroundElevated, in: Capsule())
            }
            .choiceCardButton(cornerRadius: 22)
            .disabled(coordinatorNavigation.isLocked)
        } else if hasPendingRetry {
            PendingRetryCard(
                isRetrying: isRetrying,
                retryErrorMessage: retryErrorMessage,
                onRetry: retryButtonTapped,
                errorIsRetryable: pendingRetryIsRetryable,
                troubleshootFocus: DiagnosticsFocus(errorCode: pendingRetryErrorCode, ref: nil),
                pendingCount: pendingRetryCount,
                onDiscard: discardButtonTapped,
                confirmingDiscard: $confirmingPendingRetryDiscard,
                discardKeepsRecordingInWork: pendingRetryDiscardKeepsRecording,
                onDiscardConfirmed: discardConfirmed,
                onDiscardCancelled: discardCancelled
            )
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .transition(.opacity.combined(with: .move(edge: .top)))
        } else if retryShowsStandaloneNotice, let retryErrorMessage {
            // Retiring the last retry must not hide a Work location notice.
            Text(verbatim: retryErrorMessage)
                .font(.subheadline)
                .foregroundStyle(AppColors.textSecondary)
                .padding(.horizontal, 16)
                .padding(.top, 12)
        }
    }

    // MARK: - iPhone layout

    #if os(iOS)
    private var directComposer: some View {
        VStack(spacing: 0) {
            if !isRemoteAgentConfigured {
                // No gateway yet → the composer is a gated CTA, not a live
                // field that errors on send. Deep-links straight into guided
                // setup (same as the unconfigured empty-state hero).
                LockedComposerBar {
                    openGuidedSetupFromEmptyState()
                }
            } else {
                // A project thread that cannot take a new turn says so
                // ABOVE the composer, which stays mounted: a swap would
                // drop a recording's Stop button mid-capture and reset
                // the attachment container's resolved route under
                // preserved staging. Voice lands in the draft, and
                // `sendTurn` refuses with this same sentence.
                if let refusal = projectContext.refusal(for: currentConversationID) {
                    ProjectActivityLockNotice(
                        refusal: refusal,
                        onShowInWork: showWorkForRefusalAction(refusal, conversationID: currentConversationID)
                    )
                    .transition(.opacity)
                }
                // Contextual voice hard-failure recovery — sits just above the
                // composer (whose inline `.error` banner names the failure), a
                // single user-tapped button. Never an automatic teleport.
                if let option = voiceRecovery {
                    VoiceRecoveryButton(option: option) {
                        applyVoiceRecovery(option)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .transition(.opacity)
                }
                AttachmentComposerContainer(
                    viewModel: detailVM,
                    recorder: recorder,
                    draft: $composerDraft,
                    coordinator: attachmentCoordinator,
                    onSend: { dispatch in
                        await sendTurn(
                            dispatch.text,
                            modality: .text,
                            attachments: dispatch.attachments,
                            expectedRef: dispatch.ref,
                            expectedFileLaneID: dispatch.fileLaneID,
                            expectedConversationID: dispatch.conversationID,
                            mintConversationID: dispatch.pendingConversationID
                        )
                    },
                    onVoiceResult: handleTranscriptionResult,
                    settingsVM: settingsVM,
                    pendingNewConversationRef: pickerSelectedRef,
                    onComposerEngaged: {
                        // Resolve the ref WHEN IT RUNS, never captured:
                        // the composer outlives thread switches, and a
                        // captured ref would re-check the gateway of the
                        // conversation the user just left.
                        guard let ref = presenceRef else { return }
                        GatewayPresenceMonitor.shared.observe(ref)
                    }
                )
            }
        }
    }
    #endif

    private var phoneChatContent: some View {
        ZStack {
            backgroundGradient.ignoresSafeArea()

            VStack(spacing: 0) {
                pendingRetryCard

                if showSyncedBanner {
                    syncedBanner
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // Third of three, and the order is the argument: the retry
                // card is about a recording that already exists and outranks
                // everything, and the synced banner auto-dismisses after ~3s
                // (`presentSyncedBanner()`), so it belongs above a notice that
                // stays on screen until the user acts on it or waves it off.
                if !coordinatorNavigation.isOpen, let notice = visibleDefaultGatewayNotice {
                    DefaultGatewayNoticeBanner(
                        notice: notice,
                        onOpenPersonalAI: { openPersonalAIFromNotice() },
                        onDismiss: { dismissDefaultGatewayNotice() }
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // A project conversation says whose it is, under the bar
                // and above the thread — the row's mark scrolled away with
                // the list. Inside Work the workspace frames the thread
                // instead; this host never mounts there.
                if !coordinatorNavigation.isOpen, let mark = projectContext.liveProject(for: currentConversationID) {
                    ConversationProjectHeaderLine(
                        mark: mark,
                        onShowInWork: showInWorkAction(for: currentConversationID)
                    )
                    .transition(.opacity)
                }

                threadContent
            }
        }
        #if os(iOS)
        .safeAreaInset(edge: .bottom, spacing: coordinatorNavigation.isOpen ? 0 : nil) {
            if !coordinatorNavigation.isOpen { directComposer }
        }
        #endif
        .alert(
            Text(String(localized: LocalizedStringResource(
                "send.error.mintFailed.title",
                defaultValue: "Couldn't start the conversation"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))),  // xcstrings: hardening
            isPresented: $showSendFailedAlert
        ) {
            Button(String(localized: LocalizedStringResource(
                "send.error.mintFailed.ok",
                defaultValue: "OK"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)), role: .cancel) {}  // xcstrings: hardening
        } message: {
            Text(String(localized: LocalizedStringResource(
                "send.error.mintFailed.message",
                defaultValue: "Your message is back in the composer — try sending again."
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))  // xcstrings: hardening
        }
    }

    #if os(iOS)
    private var coordinatorAction: ((UUID) -> Void)? {
        guard coordinatorNavigation.available else { return nil }
        return { id in openCoordinatorFromList(id) }
    }

    private var conversationListSheet: some View {
        NavigationStack {
            ConversationListView(
                onSelect: { id in
                    showDirectConversation(id)
                    showingList = false
                },
                onNewConversation: {
                    showingList = false
                    startNewConversation()
                },
                customGateways: customGateways,
                configuredRefs: configuredRefs,
                onOpenSettings: {
                    showingList = false
                    pendingShowSettingsFromList = true
                },
                settingsInToolbar: true,
                selectedCoordinatorID: coordinatorNavigation.selectedID,
                onOpenCoordinator: coordinatorAction,
                allowsOpeningCoordinator: canSwitchDestination
            )
        }
    }
    #endif

    private var phoneChat: some View {
        phoneChatContent
            .task { await initialLoad() }
            .projectContextRefresh(projectContext, conversationID: currentConversationID, sendError: detailVM?.sendError)
            // Presence dot lifecycle. On the host body, NOT inside the
            // `ToolbarItem` — a `.task` attached to toolbar content is not
            // reliably run. `id:` re-fires whenever the reported ref changes
            // (thread switch, picker move); the monitor's own reuse rule — a
            // verdict that is still fresh AND was built from the same gateway
            // config — is what keeps rapid switching from hammering the user's
            // server, so this side stays a plain "tell it what is on screen".
            .task(id: presenceRef) {
                if let ref = presenceRef { GatewayPresenceMonitor.shared.observe(ref) }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    Task { await refreshOnForeground() }
                    // Returning to the foreground is worth ASKING again: the
                    // Mac or the network may have moved while we were suspended.
                    // Asking is not probing — the monitor reuses the verdict it
                    // has when that verdict is fresh AND the gateway's config is
                    // unchanged, so a quick app-switch back does not flicker the
                    // dot. A real absence, or a gateway the user edited, does
                    // re-probe.
                    if let ref = presenceRef { GatewayPresenceMonitor.shared.observe(ref) }
                }
            }
            .onChange(of: currentConversationID) { oldID, newID in
                #if os(iOS)
                attachmentCoordinator.discardForNavigation(from: oldID, to: newID)
                #endif
                composerDraft = ""
                clearComposerFeedback()   // stale voice error/recovery shouldn't follow a thread switch
                if newID != nil { userPickedRefForNewChat = false }
                // The nav title follows the VM this rebuilds — it is derived, so
                // no separate refresh hop can go stale or land out of order.
                syncDetailVM()
            }
            // Leaving the chat for the list / settings sheet clears the transient
            // composer feedback ON PRESENTATION, so the banner is already gone when
            // the composer is revealed again (no slide-away flash). One combined
            // Bool watcher (SettingsRoute isn't Equatable; this also keeps the big
            // body's type-check cost down vs. two separate modifiers).
            .onChange(of: showingList || isSettingsPresented) { _, leaving in
                if leaving { clearComposerFeedback() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openConversationDeepLink)) { note in
                handleDeepLink(note)
            }
            .onReceive(NotificationCenter.default.publisher(for: .settingsDidChangeRemotely)) { _ in
                Task { await refreshConfiguredFlag() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .coordinatorSettingsDidChange)) { _ in
                Task { await coordinatorNavigation.refresh() }
            }
            #if os(iOS)
            .onChange(of: workbenchGatewayAvailability?.canSendAnywhere) { _, canSend in
                // Cannot loop: the refresh writes the value it just read back.
                guard let canSend, canSend != isRemoteAgentConfigured else { return }
                Task { await refreshConfiguredFlag() }
            }
            #endif
            .onReceive(NotificationCenter.default.publisher(for: .openGatewayFixRoute)) { _ in
                consumeGatewayFixRoute()
            }
            .onReceive(
                NotificationCenter.default.publisher(for: PendingRetryStore.queueDidChangeNotification)
            ) { _ in
                handlePendingRetryQueueChange()
            }
            .onAppear { consumeGatewayFixRoute() }
            #if os(iOS)
            .onChange(of: detailVM?.isAwaitingReply) { old, new in
                handleInFlightHaptic(from: old, to: new)
            }
            #endif
    }

    private var phoneLayout: some View {
        NavigationStack {
            phoneChat
            // The principal toolbar item below always owns the centered title
            // control (`gatewayTitleControl`: picker / clone-tappable title /
            // static title), so the nav title stays empty to avoid double-titling.
            .navigationTitle(Text(""))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if workbenchDestinationIsActive {
                    ToolbarItem(placement: .principal) {
                        gatewayTitleControl(detailVM)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    // Conversations. The glyph is `sidebar.leading` for family
                    // resemblance with the system sidebar toggle the iPad split view
                    // and the macOS window both pin leading-most in their bars — one
                    // app, one leading affordance across all three shells.
                    //
                    // It is a RESEMBLANCE, not the same control: this button toggles
                    // no sidebar, it presents the conversation list as a sheet
                    // (`showingList`), because the phone has no second column to
                    // reveal. That is why the label stays "Conversations" — the
                    // spoken name describes what the button opens, not the glyph.
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            guard workbenchDestinationIsActive else { return }
                            showingList = true
                        } label: {
                            Image(systemName: "sidebar.leading")
                        }
                        .accessibilityLabel("Conversations")  // xcstrings
                        .accessibilityIdentifier("toolbar.conversations")  // stable QA target (non-localized)
                        .disabled(coordinatorNavigation.isLocked)
                    }
                    // New conversation groups beside Conversations on the iPhone
                    // (leading, declared right after it so that is the order).
                    // Compact iPad keeps it trailing beside its native tab bar.
                    ToolbarItem(placement: phoneWorkbenchRouter == nil ? .topBarTrailing : .topBarLeading) {
                        Button {
                            guard workbenchDestinationIsActive else { return }
                            startNewConversation()
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("New conversation")  // xcstrings: chat-ui
                        .accessibilityIdentifier("toolbar.newConversation")  // stable QA target (non-localized)
                        .disabled(coordinatorNavigation.isLocked)
                    }
                    // Open Work — iPhone only; compact iPad routes through its
                    // native tab bar and receives no router. The lone trailing
                    // item on the phone bar, which keeps exactly ONE dropdown —
                    // the gateway title. The thread's own Copy item stays off
                    // the phone bar for the same budget.
                    if let router = phoneWorkbenchRouter {
                        ToolbarItem(placement: .topBarTrailing) {
                            PhoneWorkbenchFlipButton(router: router, from: .chats)
                        }
                    }
                }
            }
            .sheet(item: $settingsRoute, onDismiss: {
                Task { await handleSettingsDismiss() }
            }) { route in
                SettingsView(
                    viewModel: settingsVM,
                    initialCategory: route.category,
                    autoOpenGuidedSetup: route.autoOpenGuidedSetup
                )
                    // Force fresh `@State` (incl. the auto-open consume latch) per
                    // presentation — item-identity change doesn't contractually
                    // rebuild destination state, so pin it explicitly.
                    .id(route.id)
                    // Block swipe-to-dismiss while a buffered editor (gateway /
                    // custom voice endpoint) has unsaved edits — otherwise a
                    // swipe-down tears the pushed editor down and silently
                    // discards. The editor's Cancel/Save remain the exits.
                    .interactiveDismissDisabled(settingsVM.editorHasUnsavedChanges)
            }
            .sheet(isPresented: $showingList, onDismiss: {
                if pendingShowSettingsFromList {
                    pendingShowSettingsFromList = false
                    settingsRoute = SettingsRoute(category: nil)
                }
            }) {
                conversationListSheet
            }
            #endif
        }
    }

    #if os(iOS)
    /// The conversation the haptic observer last saw, so a thread SWITCH (which
    /// swaps `detailVM` and thus changes the observed `isAwaitingReply`) can be
    /// told apart from a genuine send/receive on the current thread.
    @State private var lastHapticConversationID: UUID?

    /// Send/receive haptics keyed off the in-flight transition: a light impact
    /// when a turn is committed (false→true) and a success notification when the
    /// reply lands (true→false). `old`/`new` are optionals because `detailVM` is
    /// nil before the first conversation is minted.
    private func handleInFlightHaptic(from old: Bool?, to new: Bool?) {
        guard !coordinatorNavigation.isOpen else { return }
        // A coinciding conversation switch = VM swap, not a real transition —
        // resync and skip so it doesn't fire a stray buzz. (nil → first-minted
        // id is NOT a switch, so the first send of a new thread still buzzes.)
        if let prev = lastHapticConversationID, prev != currentConversationID {
            lastHapticConversationID = currentConversationID
            return
        }
        lastHapticConversationID = currentConversationID
        if old != true, new == true {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } else if old == true, new == false {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }
    #endif

    /// Clear the transient above-composer feedback (the inline voice-error banner
    /// driven by `recorder.state == .error`, plus the `voiceRecovery` action row).
    /// `dismissError()` is a no-op unless the recorder is in `.error`, so this is
    /// safe to call on any navigation-away event. Called when the user leaves the
    /// chat (switches thread, opens the list, opens settings) so a stale banner
    /// doesn't survive the round trip.
    private func clearComposerFeedback() {
        recorder.dismissError()
        withAnimation(ComposerMotion.rowChange) { voiceRecovery = nil }
    }

    /// Whether an in-app settings surface is presented. `settingsRoute` is
    /// iOS-only (macOS routes settings through `MainWindowView`'s own window), so
    /// this abstracts it to keep the shared `clearComposerFeedback` watcher
    /// compiling on both platforms.
    private var isSettingsPresented: Bool {
        #if os(iOS)
        settingsRoute != nil
        #else
        false
        #endif
    }

    /// Start a fresh conversation: clear the active selection so the start
    /// empty state shows; the next send mints a fresh conversation via the
    /// existing implicit path in `sendTurn`. Mirrors the iPad library's
    /// `ConversationLibraryView.startNewConversation()`. The
    /// `onChange(of: currentConversationID)` hook clears the draft + resets the
    /// detail VM (`syncDetailVM` → nil).
    private func startNewConversation() {
        didResolveInitialConversation = true
        if coordinatorNavigation.isOpen {
            if !coordinatorNavigation.isLocked { coordinatorNavigation.newChat() }
            return
        }
        composerDraft = ""
        #if os(iOS)
        // A fresh new-chat session gets a fresh pre-minted conversation
        // identifier, so its first attachment cannot land in the folder of the
        // chat that came before it. No-ops while staging is live (the tap
        // arrived on top of files already minted against the current one) — a
        // real conversation switch below rotates through teardown instead.
        attachmentCoordinator.beginNewChatSession()
        #endif
        currentConversationID = nil
        hostMascot = MascotShuffleBag.next()  // fresh shuffle-bag pose for the new empty state
        // Drop the PREVIOUS chat's hand-pick synchronously, before the refresh
        // below can observe it — a genuinely fresh chat starts from the seed
        // ladder, not from whatever the last chat was hand-picked onto.
        userPickedRefForNewChat = false
        // Re-seed the gateway picker (`NewChatGatewaySeed`: last-used, else the
        // default) + refresh the configured list so the dropdown reappears (when
        // ≥2 are configured) pre-selected for this fresh conversation.
        Task { await refreshGatewayRoster() }
    }

    /// Rebuild the shared detail VM when the visible conversation changes.
    private func syncDetailVM() {
        if let id = currentConversationID {
            if detailVM?.conversationID != id {
                detailVM = ConversationDetailViewModel(conversationID: id)
            }
        } else {
            detailVM = nil
        }
    }

    // MARK: - Thread content

    @ViewBuilder
    private var threadContent: some View {
        if coordinatorNavigation.isOpen {
            CoordinatorChatView(navigation: coordinatorNavigation, onOpenTask: showDirectConversation)
        } else if !isRemoteAgentConfigured {
            unconfiguredEmptyState
        } else if let vm = detailVM {
            ConversationThreadView(
                viewModel: vm, settingsVM: settingsVM, emptyMascot: hostMascot,
                // A refused project thread offers no Retry chip either — an
                // explicit retry is a new turn the store would refuse the same.
                allowsNewAttempts: projectContext.allowsNewTurns(for: vm.conversationID)
            )
                .id(vm.conversationID)
        } else {
            startEmptyState
        }
    }

    private var unconfiguredEmptyState: some View {
        UnconfiguredEmptyState(mascot: hostMascot) {
            #if os(iOS)
            openGuidedSetupFromEmptyState()
            #endif
        }
    }

    #if os(iOS)
    /// Deep-link the unconfigured empty-state / locked-composer CTA STRAIGHT into
    /// guided setup: present Settings on Personal AI + arm the auto-open latch, so
    /// the user lands on the primer without hunting for the "Guided Setup" row. The
    /// `settingsRoute == nil` guard drops a rapid double-tap (a 2nd tap would mint a
    /// fresh route UUID mid-presentation and confuse the latch).
    private func openGuidedSetupFromEmptyState() {
        guard settingsRoute == nil else { return }
        settingsRoute = SettingsRoute(category: .personalAI, autoOpenGuidedSetup: true)
    }
    #endif

    private var startEmptyState: some View {
        VStack(spacing: 16) {
            EmptyStateMascot(pose: hostMascot, height: 150)
            Text("Type a message or tap the mic.")  // xcstrings: composer
                .font(.callout)
                .foregroundStyle(AppColors.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dismissesKeyboardOnEmptySpaceInteraction()
    }

    private var backgroundGradient: some View {
        LinearGradient(
            colors: [AppColors.gradientStart, AppColors.gradientEnd],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// Transient confirmation that a gateway just arrived via iCloud sync — the
    /// "set up later on this device, then it synced over from your Mac" path.
    /// Auto-dismisses; rendered inline atop `phoneLayout` (iOS compact + macOS).
    /// Cross-platform (NOT inside the iOS-only block above).
    private var syncedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.icloud")
                .font(.title3)
                .foregroundStyle(AppColors.brandAmber)
            Text("Synced from your other device")  // xcstrings: cross-device-sync
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppColors.textPrimary)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
        )
    }

    /// Show the synced banner, then auto-dismiss after ~3s. Idempotent enough:
    /// a second sync event just restarts the visible window.
    private func presentSyncedBanner() {
        withAnimation { showSyncedBanner = true }
        Task {
            try? await Task.sleep(for: .seconds(3))
            await MainActor.run { withAnimation { showSyncedBanner = false } }
        }
    }

    // MARK: - Default-gateway notice

    /// The resolved notice minus anything the user waved off this session.
    private var visibleDefaultGatewayNotice: DefaultGatewayNotice? {
        guard let notice = defaultGatewayNotice else { return nil }
        if let key = notice.dismissalKey, key == dismissedGatewayNoticeKey { return nil }
        return notice
    }

    /// Wave the notice off. The two SESSION states park their identity in
    /// `dismissedGatewayNoticeKey`; `.adopted` has no key because acknowledging
    /// the STORED record is what dismisses it — that acknowledgment survives a
    /// relaunch, and clearing it lets the slot fall through to a broken-default or
    /// no-default notice when the pointer is unhappy again.
    private func dismissDefaultGatewayNotice() {
        guard let notice = defaultGatewayNotice else { return }
        if let key = notice.dismissalKey {
            withAnimation { dismissedGatewayNoticeKey = key }
        } else {
            Task {
                await SettingsManager.shared.acknowledgeDefaultAdoptionNotice()
                await refreshGatewayRoster()
            }
        }
    }

    /// Land on Settings → Personal AI, which shows BOTH doors: pick a different
    /// gateway, or finish setting up the named one. Same `settingsRoute == nil`
    /// double-tap guard as `openGuidedSetupFromEmptyState()` — a second tap would
    /// mint a fresh route UUID mid-presentation.
    ///
    /// The guard is INSIDE the body rather than around the declaration (the shape
    /// `openGuidedSetupFromEmptyState` takes) because the banner that calls this
    /// renders in the cross-platform `phoneLayout` stack; `settingsRoute` is the
    /// iOS-only presentation state.
    private func openPersonalAIFromNotice() {
        #if os(iOS)
        guard settingsRoute == nil else { return }
        settingsRoute = SettingsRoute(category: .personalAI)
        #endif
    }

    /// Land a headless fix request (`GatewayFixRoute.request()`) on
    /// Settings → Personal AI.
    ///
    /// `consumeIfStillBroken()` is one-shot read-and-clear, so this is called from
    /// BOTH an `.onReceive` of `.openGatewayFixRoute` and an `.onAppear`: a warm
    /// app hears the post, and a cold launch is asked BEFORE this view mounts and
    /// misses the post entirely. Both of this file's layout branches carry the
    /// pair, because only one of the two is ever mounted at a time.
    ///
    /// It re-reads the default before navigating and drops a request whose
    /// problem is already solved — gateway definitions sync and a Keychain that
    /// has become readable can make the same pointer sendable with no pointer
    /// write at all. `MainWindowView` lands the same request through the same
    /// call, so the two roots cannot disagree about when the route still stands.
    ///
    /// THE GUARD COMES BEFORE THE CLAIM. `settingsRoute` drives `.sheet(item:)` /
    /// `.fullScreenCover(item:)` keyed on `route.id`, so assigning a fresh route
    /// over a presented one tears the surface down and takes any half-typed
    /// bearer token with it — the same reason `openPersonalAIFromNotice()` and
    /// `openGuidedSetupFromEmptyState()` guard. And `consumeIfStillBroken()` is a
    /// one-shot read-and-clear, so claiming first and guarding second would SPEND
    /// the route and navigate nowhere. A route left unclaimed here is DEFERRED,
    /// not dropped: Settings is already on screen, which is where it wanted to
    /// send the user, and `handleSettingsDismiss()` runs this again when that
    /// surface goes away — so a user who accepts a refusal's offer from inside
    /// Settings → Voice still lands on Personal AI when they tap Done.
    private func consumeGatewayFixRoute() {
        Task {
            #if os(iOS)
            guard settingsRoute == nil else { return }
            #endif
            guard await GatewayFixRoute.consumeIfStillBroken() else { return }
            #if os(iOS)
            // Re-checked after the suspension: a sibling may have presented
            // Settings while the default was being re-read, and it presents the
            // same category, so dropping the spent route disturbs nothing.
            guard settingsRoute == nil else { return }
            settingsRoute = SettingsRoute(category: .personalAI)
            #endif
        }
    }

    // MARK: - Lifecycle

    private func initialLoad() async {
        // Route a duration-cap auto-stop through the SAME success handler as a
        // mic-tap stop (Part 1e): a capped recording must POPULATE the field, not
        // vanish. Idempotent — re-assigning the closure on every `.task` is safe.
        recorder.onAutoStopResult = { result in
            Task { await handleTranscriptionResult(result) }
        }
        await refreshConfiguredFlag()
        // Opening a chat is a launch preference, never a foreground effect.
        // A notification tap, a selection or a draft always takes precedence.
        if !Task.isCancelled, !didResolveInitialConversation, canRestoreChat,
           coordinatorNavigation.available, coordinatorNavigation.startsHere {
            coordinatorNavigation.open(ConversationRecord.coordinatorHomeID)
            didResolveInitialConversation = true
        }
        await refreshPendingRetryState()
        // Warm the header memo BEFORE any VM is built (the first one is minted by
        // `syncDetailVM()` at the end of this function), so the first thread opened
        // this session draws its gateway on frame one instead of the generic
        // "Personal AI" placeholder while its resolve walks the store. macOS warms
        // from `MenuBarCoordinator`; this is the iOS/iPadOS half, and it became
        // load-bearing when the nav title started deriving from the VM.
        //
        // Ordered AFTER the configured flag on purpose: the warm forces the
        // persistent-store load plus a full conversation fetch, and
        // `isRemoteAgentConfigured` starts false — putting it first held a
        // configured user on the "connect a gateway" empty state for the length of
        // that fetch on every cold launch.
        await ConversationDetailViewModel.warmHeaderMemo()
        // Proactively hydrate the Apple on-device model state so the pre-mic
        // gate has a warm cache (no hot-path latency on the first mic tap). Cheap
        // no-op when the active STT is a cloud provider; the gate re-checks the
        // active provider itself before presenting anything.
        await settingsVM.checkAppleModelStatus()
        #if !os(watchOS)
        // Cold-launch top-up: ensure the Standard on-device model is installed
        // before any headless trigger (Shortcut / CarPlay / Watch relay) fires.
        // Self-gates on Apple active + Speech Recognition authorized; a no-op when
        // the model is already on disk.
        await AppleSpeechPreparer.prepareStandardIfAuthorized()
        #endif
        guard !Task.isCancelled, !didResolveInitialConversation else { return }
        await restoreLastChat(onLaunch: true)
        guard !Task.isCancelled else { return }
        didResolveInitialConversation = true
        syncDetailVM()
    }

    private var canRestoreChat: Bool {
        currentConversationID == nil && !coordinatorNavigation.isOpen && !userPickedRefForNewChat
            && composerDraft.isEmpty && canSwitchDestination && !showingList && !isSettingsPresented
    }

    private func refreshOnForeground() async {
        // Synced-roster catch-up FIRST (custom gateways + custom voice
        // endpoints): a peer's Forget or endpoint delete can land in the KVS
        // cache with no change notification (applied while suspended) — adopt
        // it before `refreshConfiguredFlag` re-reads gateway state, so the
        // stale row leaves the Personal AI / Voice list this foreground, not
        // the next.
        await SettingsManager.shared.catchUpSyncedRostersOnActivate()
        await refreshConfiguredFlag()
        await refreshPendingRetryState()
        // Share Extension drain hook. On every foreground, drain any envelopes
        // the share extension queued into the App-Group inbox — claim, classify,
        // (upload), append, assemble, dispatch. The actor serializes concurrent
        // drains (this + a notification tap firing near-simultaneously); an empty
        // inbox is a cheap no-op.
        await SharedInboxDrainer.shared.drain()
        // Fill header-memo entries for rows this foreground introduced — a
        // CloudKit import that landed while suspended, or a share-extension turn
        // the drain above just minted — so opening one draws its gateway on frame
        // one. Deliberately here and NOT on `.conversationsDidChange` (which
        // macOS uses): that notification also fires on every message append, and
        // a full-table warm per append is a cost a phone should not pay. Locally
        // minted and cloned rows are seeded at mint by `seedHeaderIdentity`.
        await ConversationDetailViewModel.warmHeaderMemo()
        // Silent foreground catch-up. Re-read the local store into the on-screen
        // list + open thread (covers a CloudKit import that landed while the app
        // was suspended and whose remote-change post fired before/without a live
        // observer), and re-check iCloud account/event health. The dedicated
        // `.conversationsNeedLocalRefresh` (NOT `.conversationsDidChange`) skips the
        // heavier share-target/menu-bar/CarPlay side effects on every foreground.
        NotificationCenter.default.post(name: .conversationsNeedLocalRefresh, object: nil)
        await CloudSyncMonitor.shared.refresh()
        #if !os(watchOS)
        // Foreground top-up: re-warm the Standard on-device model if it got
        // evicted under disk pressure, so a headless trigger after a long
        // background isn't a cold race. Self-gates + no-ops when already installed.
        await AppleSpeechPreparer.prepareStandardIfAuthorized()
        #endif
    }

    /// Re-evaluate configured state after the Settings sheet closes. Dismissing
    /// a sheet is NOT a scenePhase transition, so `refreshOnForeground` never
    /// fires — without this the home screen stays on the unconfigured empty
    /// state (and conversation-row taps appear to do nothing) right after the
    /// user adds a gateway. The post-dismiss `restoreLastChat(onLaunch:)`
    /// honors `OnLaunchMode` — under `.startNewConversation` it stays empty
    /// even if conversations exist, which is the intended landing.
    private func handleSettingsDismiss() async {
        // Belt-and-braces: the sheet is gone, so no editor is open — clear the
        // flag so a stale `true` can't keep the next presentation's swipe blocked.
        settingsVM.editorHasUnsavedChanges = false
        await refreshConfiguredFlag()
        await refreshPendingRetryState()
        await restoreLastChat(onLaunch: false)
        // A fix route that arrived while a Settings surface was up was left ARMED
        // rather than spent — the presentation guard refuses to assign a fresh
        // route over a presented sheet. Nothing else re-runs the claim, so a user
        // who accepted a refusal's offer to continue in the app while sitting in
        // Settings → Voice would tap Done and land nowhere. Re-consume here; the
        // claim is one-shot, so an unarmed route is a no-op.
        // `MainWindowView`'s `.onChange(of: showingSettings)` is the macOS twin.
        //
        // ONE dismissal collects nothing: the one a NEWER conversation action
        // caused — `handleDeepLink` tearing this surface down to show a tapped
        // reply. A route describes a STATE, not an appointment, so it must not
        // outrank an explicit request for specific content. Skipping SPENDS
        // nothing: the route stays armed for the next ordinary Done.
        if settingsClosedForConversationAction {
            settingsClosedForConversationAction = false
        } else {
            consumeGatewayFixRoute()
        }
    }

    /// Refresh the pending-retry card's presence AND its arming error code
    /// together, so the card and its Troubleshoot affordance stay in sync across
    /// every lifecycle / foreground / dictation-result path. Both are cheap
    /// metadata-only reads (no audio load).
    ///
    /// The retryability flag is RESTORED here rather than re-derived from the
    /// stored code. That code is the card's DIAGNOSIS and never its verdict: it
    /// describes one capture — the newest — while this card speaks for the whole
    /// queue behind it, and it is a memory of a failure that already happened,
    /// which no re-read can tell apart from one the person has since fixed. A
    /// terminal verdict withdraws Retry for the session it was earned in, where
    /// `attemptPendingRetry` writes it; this refresh is the hand-back, once the
    /// user has had a chance to act on the remedy.
    private func refreshPendingRetryState() async {
        // A full re-read IS the consumption of a skipped announcement, so no
        // exit that runs one leaves the flag standing for a second refresh.
        pendingRetryQueueChangeMissed = false
        // The COUNT rather than a boolean, because the card has to say how many
        // are waiting and both readings come from one metadata-only scan. It
        // counts what is waiting for a PERSON: a capture whose own lane still
        // holds it is being worked on, and raising a Try Again over it is this
        // card interrupting a recording that is going fine.
        pendingRetryCount = await PendingRetryStore.shared.waitingCount()
        hasPendingRetry = pendingRetryCount > 0
        pendingRetryErrorCode = await PendingRetryStore.shared.pendingErrorCode()
        // Deriving this from the code above withheld Retry from every recording
        // BEHIND a newest one whose stored verdict was terminal — and the relay
        // parks exactly that entry, a published Work recording whose words a
        // missing key refused, over a Chat capture that a reconnect would have
        // sent. It never gave the button back either, because the same persisted
        // code reads terminal again however the key was restored. The menu bar's
        // popover has always gated its Retry on the count alone; this is the
        // same rule on the phone.
        pendingRetryIsRetryable = true
        // A sticky terminal line belongs to the verdict that withdrew the
        // button, so it goes when the button comes back. Left standing it would
        // read "trying again would reach the same answer" beside a live Retry.
        retryErrorMessage = nil
    }

    /// The queue changed under a surface that is ALREADY on screen.
    ///
    /// Every other refresh above hangs off a lifecycle hop — launch, foreground,
    /// Settings dismissal — and the phone root gets none of them while it sits
    /// foregrounded. A capture parked by another surface in that window is
    /// therefore invisible here until the next background/foreground round trip:
    /// CarPlay queues a failed transcription and speaks "Add the words on your
    /// iPhone", the Watch relay parks a published Work recording and its wrist
    /// receipt says the same, and the phone this sentence names shows no card at
    /// all. `PendingRetryStore` announces both the arm and the retirement for
    /// exactly this reason; the menu bar's `DictationService` was its only
    /// listener.
    ///
    /// SKIPPED while this surface owns the queue, on two states it can read for
    /// itself. A retry in flight writes the card's verdict on every exit of its
    /// own (including the sticky terminal line this refresh clears), and a
    /// discard confirmation is an alert attached to the card a refresh could
    /// take off screen mid-question.
    ///
    /// A skip is REMEMBERED, because the announcement comes once and nothing
    /// re-posts it: the exits re-read the queue for the capture they were
    /// working on, not for one another surface parked meanwhile, so a change
    /// stepped aside for was simply lost until the next lifecycle hop.
    private func handlePendingRetryQueueChange() {
        guard !isRetrying, !confirmingPendingRetryDiscard else {
            pendingRetryQueueChangeMissed = true
            return
        }
        Task { await refreshPendingRetryState() }
    }

    /// Consume a queue change this surface stepped aside for, without
    /// overwriting the verdict the run that stepped aside just wrote.
    ///
    /// The COUNT and the card's presence only. A retry writes its own diagnosis
    /// and its own sticky line on every exit — that line is the whole remedy
    /// once Retry is withheld — so a full refresh here would clear the sentence
    /// the person is reading in order to re-state a code about somebody else's
    /// capture. The count is read from the STORE rather than adjusted, because
    /// what arrived while this surface was busy is unknown to it: an arm, a
    /// retirement, or several.
    ///
    /// `keepingVerdict: false` is the exit that decided nothing — a cancelled
    /// discard confirmation — and there the full refresh is the right answer.
    @MainActor
    private func consumePendingRetryQueueChange(keepingVerdict: Bool) async {
        guard pendingRetryQueueChangeMissed else { return }
        pendingRetryQueueChangeMissed = false
        guard keepingVerdict else {
            await refreshPendingRetryState()
            return
        }
        pendingRetryCount = await PendingRetryStore.shared.waitingCount()
        withAnimation { hasPendingRetry = pendingRetryCount > 0 }
    }

    private func refreshConfiguredFlag() async {
        let hadConfiguredGateway = !configuredRefs.isEmpty
        await coordinatorNavigation.refresh()
        let refs = await refreshGatewayRoster()
        // Strict configured flag: a usable gateway needs a URL AND (for `.bearer`)
        // a token — never URL alone. The old `remoteAgentSnapshot() != nil` was
        // URL-gated and could read "ready" with no key, showing the composer when
        // a send would fail closed. Align with the strict predicate used
        // everywhere else (`configuredRemoteAgentRefs()`).
        //
        // Through `GatewayGate` rather than inline, so this and the macOS window
        // are provably the same question — they drifted once, and the macOS half
        // is in a file the suite never compiles.
        isRemoteAgentConfigured = GatewayGate.canSendAnywhere(configured: refs)
        #if os(iOS)
        workbenchGatewayAvailability?.update(canSendAnywhere: isRemoteAgentConfigured)
        #endif

        // Cross-device "set up later, then it synced" path: a gateway just
        // appeared where there was none. Gate on the FIRST load (an
        // already-configured gateway at launch is not a sync event) and on the
        // empty → non-empty transition (never an ordinary edit), so the transient
        // banner reads as sync magic, not a glitch.
        if didCompleteInitialConfiguredLoad, !hadConfiguredGateway, !refs.isEmpty {
            presentSyncedBanner()
        }
        didCompleteInitialConfiguredLoad = true
    }

    /// Re-read the configured roster and re-seed the new-chat picker selection.
    /// Returns the configured refs so the caller drives its own derived state
    /// from the SAME snapshot rather than re-reading a moved one.
    ///
    /// Every awaited value is gathered BEFORE anything is published, and both the
    /// staging lock and the user's hand-pick are read AFTER the last suspension.
    /// Reading them before it was the bug: `startNewConversation()` fires this
    /// task and returns immediately, so the picker is live while this is still
    /// suspended — the resumed task then overwrote a gateway the user had since
    /// chosen, visibly in the title and in the ref the next send seals.
    @discardableResult
    private func refreshGatewayRoster() async -> [RemoteAgentRef] {
        // ONE actor turn for all four values. Do NOT split this back into separate
        // awaits, and do NOT move any read below the guards: every suspension here
        // is a window in which the picker can move under a resumed refresh, which
        // is the exact bug the hand-pick flag was introduced to close. A read
        // placed inside the `if` below would look like careful defensive code and
        // would reopen it.
        let snapshot = await SettingsManager.shared.newChatPickerSnapshot()
        let refs = snapshot.configuredRefs

        // A roster refresh re-seeds the picker, so the ref the toolbar is
        // reporting on may have just changed underneath it — re-stating what is
        // on screen is this host's entire contribution. Whether that ref needs a
        // PROBE is the monitor's call, not ours: it reuses a verdict that is
        // still fresh and was built from the same URL / token / auth scheme /
        // pin, and re-probes when any of those moved. So a settings-close that
        // touched nothing costs no request, while an edited gateway cannot keep
        // greening on a verdict about its old config.
        //
        // `defer`, not a line before each `return`: this function has two exits and
        // both have to re-state, and it must run AFTER the re-seed below or it would
        // observe the OUTGOING pick. Twin of `MainWindowView.refreshConfiguredBackends()`.
        defer {
            if let ref = presenceRef { GatewayPresenceMonitor.shared.observe(ref) }
        }

        configuredRefs = refs
        customGateways = snapshot.badgeRoster
        // ABOVE the guard, deliberately: the default pointer is a property of the
        // DEVICE, not of the chat on screen. Below the guard this would freeze at
        // whatever it said the last time the user stood on the empty state, so a
        // default that broke while a thread was open would never be mentioned.
        defaultGatewayNotice = DefaultGatewayNotice.resolve(
            resolution: snapshot.resolution,
            roster: snapshot.badgeRoster,
            pendingAdoption: snapshot.pendingAdoptionNotice
        )
        // Inside a thread the picker is hidden, so the selection is irrelevant.
        guard currentConversationID == nil, !attachmentGatewaySelectionLocked,
              !coordinatorNavigation.isOpen || composerDraft.isEmpty else { return refs }
        // A hand-pick outranks the seed until this chat is minted or the user
        // starts another one. It yields only when the picked gateway is no longer
        // configured at all — and then to the seed ladder, never to another
        // invalid selection.
        if !userPickedRefForNewChat || !refs.contains(pickerSelectedRef) {
            pickerSelectedRef = NewChatGatewaySeed.resolve(
                configured: refs,
                lastUsed: snapshot.lastUsedRef,
                persistedDefault: snapshot.defaultRef
            )
            userPickedRefForNewChat = false
        }
        return refs
    }

    /// Preserve the direct quick-capture pointer. If the fallback is the most
    /// recent task in a Coordinator chat, restore the chat as a whole.
    private func restoreLastChat(onLaunch: Bool) async {
        guard canRestoreChat, await SettingsManager.shared.getOnLaunchMode() == .resumeLastConversation else { return }
        let destination: UUID
        let group: UUID?
        if let active = await SettingsManager.shared.resolveActiveConversationID() {
            destination = active
            group = nil
        } else {
            guard let recent = try? await ConversationStore.shared.fetchConversations().first else { return }
            destination = recent.id
            group = recent.coordinatorID
        }
        guard !Task.isCancelled, !onLaunch || !didResolveInitialConversation, canRestoreChat else { return }
        if let group, coordinatorNavigation.available {
            coordinatorNavigation.open(group)
        } else {
            currentConversationID = destination
            syncDetailVM()
        }
    }

    // MARK: - Notification deep-link

    private func showDirectConversation(_ id: UUID) {
        guard workbenchDestinationIsActive, !coordinatorNavigation.isLocked else { return }
        didResolveInitialConversation = true
        if coordinatorNavigation.isOpen { coordinatorNavigation.leave() }
        currentConversationID = id
    }

    private func openCoordinatorFromList(_ id: UUID) {
        openCoordinator(id)
        if coordinatorNavigation.selectedID == id { showingList = false }
    }

    private func handleDeepLink(_ note: Notification) {
        guard let idString = note.userInfo?[NotificationDeepLink.conversationIDKey] as? String,
              let id = UUID(uuidString: idString) else { return }
        showingList = false
        #if os(iOS)
        // A newer, EXPLICIT request for content. Tearing the Settings surface down
        // fires its `onDismiss`, which is where a deferred gateway fix route gets
        // collected — and collecting it there would re-present Settings on top of
        // the very thread the user tapped a notification to reach. Mark the close
        // so `handleSettingsDismiss()` skips that one collection; the route is
        // skipped, never spent, so the next ordinary Done still lands it.
        //
        // Only when a surface is actually up: set unconditionally, the marker
        // survives a deep link that dismissed nothing and then swallows an
        // unrelated later close. `MainWindowView` is the macOS twin, where
        // `leaveSettingsForConversationAction`'s `guard showingSettings` does the
        // same job.
        if settingsRoute != nil { settingsClosedForConversationAction = true }
        settingsRoute = nil
        #endif
        // A notification tap is an explicit navigation, including when Work
        // is on screen or the old Coordinator chat is completing a lookup.
        didResolveInitialConversation = true
        if coordinatorNavigation.isOpen { coordinatorNavigation.leave() }
        currentConversationID = id
    }

    // MARK: - Turn handling

    /// Route an STT result from the in-app mic (the mic-tap path AND the
    /// duration-cap auto-stop path, which `recorder.onAutoStopResult` forwards
    /// here too — Part 1e). On success the transcript POPULATES the composer
    /// draft for review/edit instead of auto-sending (Part 1a): the user then
    /// taps Send once to ship text + staged attachments together. We do NOT
    /// touch `attachmentCoordinator` here — staged tiles must survive a dictation
    /// so the photo isn't silently dropped (the attachment-drop bug fix). The
    /// `hasPendingRetry` refresh stays on both branches.
    private func handleTranscriptionResult(_ result: Result<String, AppError>) async {
        switch result {
        case .success(let text):
            // The landing rides the composer's capture-slot spring: the slot
            // collapsed one pass earlier (the recorder goes idle before it
            // returns the transcript), so the field growing on the same curve
            // reads as one motion rather than a collapse and then a jump.
            withAnimation(ComposerMotion.landing) {
                voiceRecovery = nil
                composerDraft = appendingTranscript(text, to: composerDraft)
            }
            AccessibilityAnnouncer.announce(LocalizedStringResource(
                "voice.announce.transcriptAdded",
                defaultValue: "Transcript added"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            await refreshPendingRetryState()
        case .failure(let error):
            await refreshPendingRetryState()
            // Voice hard failure (Workstream A): the missing-model case no longer
            // reaches here — it self-heals upstream in `InAppAudioRecorder`. What
            // remains is a GENUINE hard failure (unsupported language, or a model
            // self-heal that couldn't complete and surfaced as
            // `appleSpeechModelNotInstalled`). Keep the composer's inline `.error`
            // banner and add ONE contextual, USER-TAPPED recovery — never an
            // automatic teleport. If a cloud STT key is configured → "Use cloud
            // voice"; else → "Open Voice Settings".
            if isVoiceHardFailure(error) {
                let option = await resolveVoiceRecovery()
                withAnimation(ComposerMotion.rowChange) { voiceRecovery = option }
                return
            }
            withAnimation(ComposerMotion.rowChange) { voiceRecovery = nil }
            // De-duplicate error surfaces: a retryable failure that armed the
            // pending-retry card would otherwise ALSO leave the composer's red
            // error banner up — two surfaces for one failure. The card carries
            // the actionable Retry, so it wins; the composer banner remains the
            // sole surface for non-retryable errors (no card arms for those),
            // and for the rare retryable error whose card save failed.
            if error.shouldPreserveForRetry, hasPendingRetry {
                recorder.dismissError()
            }
        }
    }

    /// A GENUINE voice hard failure that warrants the contextual recovery button
    /// (NOT a transient / retryable error). With self-heal upstream, the missing-
    /// model case (`appleSpeechModelNotInstalled`) only reaches here when the
    /// download itself failed; `appleSpeechLanguageUnsupported` is always a hard
    /// failure.
    private func isVoiceHardFailure(_ error: AppError) -> Bool {
        switch error {
        case .appleSpeechModelNotInstalled, .appleSpeechLanguageUnsupported:
            return true
        default:
            return false
        }
    }

    /// Resolve the ONE contextual recovery arm: "Use cloud voice" when a cloud
    /// STT key is already configured, else "Open Voice Settings".
    private func resolveVoiceRecovery() async -> VoiceRecoveryOption {
        if let cloudID = await SettingsManager.shared.firstConfiguredCloudSTTPresetID() {
            return .useCloud(presetID: cloudID)
        }
        return .openVoiceSettings
    }

    /// Apply a user-tapped voice recovery: switch to the configured cloud preset,
    /// or open Settings → Voice (user-initiated). Clears the error banner + the
    /// recovery affordance either way.
    private func applyVoiceRecovery(_ option: VoiceRecoveryOption) {
        recorder.dismissError()
        withAnimation(ComposerMotion.rowChange) { voiceRecovery = nil }
        switch option {
        case .useCloud(let presetID):
            Task { await SettingsManager.shared.setActivePresetID(presetID) }
        case .openVoiceSettings:
            #if os(iOS)
            settingsRoute = SettingsRoute(category: .voice)
            #else
            break
            #endif
        }
    }

    /// Forward an STT transcript to the converse path on the visible
    /// conversation. Mints a fresh conversation if none is selected (first
    /// turn in an empty state). The SHARED detail VM owns the in-flight UX,
    /// so the on-screen thread renders the optimistic bubble, the thinking
    /// indicator, and the Cancel affordance for the same turn.
    ///
    /// `mintConversationID` is the identifier a composer dispatch already minted
    /// its file-server keys under, so the row this creates adopts the folder
    /// those files are in. It is deliberately SEPARATE from
    /// `expectedConversationID`, the nil-means-new-chat ownership sentinel — one
    /// says "create this identifier", the other says "the composer sealed against
    /// this visible conversation", and conflating them turns every new-chat send
    /// into a rejected dispatch. The voice path has no dispatch and passes
    /// neither, so its mint takes a fresh identifier.
    // MARK: - Work project routes

    /// The router that can reveal Work from this shell: the phone's own, or
    /// the wide shell's (iPad). Nil in a shell without a desk → the header
    /// names the project but is not a control.
    private var workRouter: PersonalWorkbenchRouter? {
        #if os(iOS)
        if let phoneWorkbenchRouter { return phoneWorkbenchRouter }
        #endif
        return personalWorkbenchModel?.router
    }

    private func showInWorkAction(for conversationID: UUID?) -> (() -> Void)? {
        guard let conversationID, let router = workRouter, router.canShowInWork else { return nil }
        return {
            // The list sheet would otherwise sit over Work.
            showingList = false
            router.showConversationInWork(conversationID)
        }
    }

    private func showWorkForRefusalAction(_ refusal: WorkProjectAccessError, conversationID: UUID?) -> (() -> Void)? {
        guard let router = workRouter, router.canShowInWork,
              let project = projectContext.liveProject(for: conversationID) else { return nil }
        return {
            showingList = false
            router.showWorkForRefusal(project.id, refusal)
        }
    }

    private func sendTurn(
        _ text: String,
        modality: TurnModality = .voice,
        attachments: [PendingAttachment] = [],
        expectedRef: RemoteAgentRef? = nil,
        expectedFileLaneID: String? = nil,
        expectedConversationID: UUID? = nil,
        mintConversationID: UUID? = nil,
        retryGateway: SettingsManager.RemoteAgentSnapshot? = nil
    ) async -> Bool {
        guard !coordinatorNavigation.isOpen else { return false }
        // The queue clear suspends. Do not start a chat after a new pick.
        if let retryGateway, expectedConversationID == nil, pickerSelectedRef != retryGateway.ref {
            return false
        }
        // A project thread that cannot take a new turn refuses HERE, before
        // any mint or upload — every iPhone and iPad send (composer, mic,
        // hardware ⌘Return) funnels through this function, so the visible lock
        // is not the only gate. The draft and staging stay; the typed reason
        // lands as the notice the locked bar would have shown.
        if let target = expectedConversationID ?? currentConversationID,
           let refusal = projectContext.refusal(for: target) {
            detailVM?.setSendNotice(ProjectActivityRefusalCopy(refusal).sentence)
            return false
        }
        // A sealed composer dispatch may target either one established
        // conversation or a genuine new-chat mint. Never reinterpret nil as
        // "whatever thread happens to be visible now".
        if expectedRef != nil {
            guard ComposerDispatchOwnership.matches(
                sealedConversationID: expectedConversationID,
                activeConversationID: currentConversationID
            ) else {
                detailVM?.reportComposerDispatchRejection()
                return false
            }
        }
        // Ensure we have a visible conversation + VM; mint one bound to the
        // gateway-picker selection on first turn. The selection is seeded in the
        // empty state by `NewChatGatewaySeed` (last-used, else the default), then
        // driven by the title dropdown when ≥2 gateways are configured. Once
        // minted, `currentConversationID` is non-nil → the picker is gated off and
        // the thread is locked to this backend.
        //
        // `mintedRef` outlives this block so the last-used pointer can be recorded
        // AFTER the turn is locally accepted, far below — a row can be adopted and
        // still have its first dispatch rejected, and that must not count as
        // "started a conversation here".
        var mintedRef: RemoteAgentRef?
        if currentConversationID == nil {
            let mintRef = expectedRef ?? pickerSelectedRef
            if let fresh = try? await ConversationStore.shared.createConversation(
                id: mintConversationID ?? UUID(),
                backend: mintRef.rawString
            ) {
                // Hand the row's identity to the header memo BEFORE the selection
                // moves: `currentConversationID` going non-nil gates the picker
                // off and hands the title to `detailVM`, whose fresh VM would
                // otherwise open on the generic "Personal AI" placeholder while
                // its resolve walks the store.
                //
                // Deliberately ABOVE the ownership guard, not between it and the
                // commit it protects — that guard must be the last thing before
                // the selection moves, with no suspension in between. The cost is
                // that an abandoned mint leaves one stale memo entry keyed by a
                // deleted UUID: bounded, never looked up again, and cheaper than
                // reopening the race this guard exists to close.
                await ConversationDetailViewModel.seedHeaderIdentity(
                    for: fresh,
                    ref: mintRef,
                    hasTurns: false
                )
                guard !coordinatorNavigation.isOpen, ComposerMintOwnership.resolve(
                    sealedConversationID: expectedConversationID,
                    activeConversationIDAfterMint: currentConversationID
                ) == .adoptFreshConversation else {
                    // `createConversation` suspends. If the user selected an
                    // existing conversation while the empty row was being
                    // minted, never steal the selection back to the mint.
                    // Delete only our unused empty row through the store's
                    // normal single-conversation path.
                    try? await ConversationStore.shared.deleteConversation(id: fresh.id)
                    if expectedRef != nil {
                        detailVM?.reportComposerDispatchRejection()
                    } else {
                        withAnimation(ComposerMotion.landing) {
                            composerDraft = appendingTranscript(text, to: composerDraft)
                        }
                        showSendFailedAlert = true
                    }
                    return false
                }
                currentConversationID = fresh.id
                // AFTER the adopt-guard and the commit, mirroring the macOS twin in
                // `MenuBarCoordinator.handleTypedText`: this records that a row was
                // actually minted and adopted, not merely that one was attempted.
                mintedRef = mintRef
            } else {
                // Mint failure (rare Core Data write error, e.g. disk-full).
                // Sealed composer sends retain their own draft/tiles until this
                // returns true. Legacy voice paths still need the historical
                // host-side text restoration below.
                if expectedRef == nil {
                    withAnimation(ComposerMotion.landing) {
                        composerDraft = appendingTranscript(text, to: composerDraft)
                    }
                }
                if retryGateway == nil { showSendFailedAlert = true }
                return false
            }
        }
        guard let conversationID = currentConversationID else { return false }
        if let expectedConversationID,
           conversationID != expectedConversationID {
            detailVM?.reportComposerDispatchRejection()
            return false
        }
        if let expectedRef {
            guard let raw = try? await ConversationStore.shared
                .fetchConversation(id: conversationID)?.backend,
                  RemoteAgentRef(rawString: raw) == expectedRef else {
                detailVM?.reportComposerDispatchRejection()
                return false
            }
        }
        if detailVM?.conversationID != currentConversationID { syncDetailVM() }
        guard !coordinatorNavigation.isOpen, currentConversationID == conversationID,
              let vm = detailVM,
              vm.conversationID == conversationID else { return false }
        if let expectedRef {
            let accepted = await vm.submitUserTurnAwaitingLocalAcceptance(
                text,
                modality: modality,
                attachments: attachments,
                expectedRef: expectedRef,
                expectedFileLaneID: expectedFileLaneID,
                expectedGatewaySnapshot: retryGateway
            )
            // Record the gateway ONLY once the turn is durably appended. Everything
            // above this line can still reject — the VM going busy, the route or
            // file lane moving, the append failing — and a rejected turn is not a
            // conversation the user started.
            //
            // Inline, never a detached `Task`: the pointer is cleared whenever the
            // user states fresh gateway intent (choosing a default, forgetting a
            // gateway), and an unordered write could land after such a clear and
            // resurrect the value it was meant to retire.
            if accepted, retryGateway == nil, let mintedRef {
                await SettingsManager.shared.setLastUsedRemoteAgentRef(mintedRef)
            }
            return accepted
        }
        // Legacy voice/retry path: `sendUserTurn` is `Void` and this branch returns
        // `true` unconditionally, so there is no acceptance signal to hang a
        // last-used write on. Deliberately NOT recorded — this lane is a retry of
        // something already sent, not a fresh statement of which gateway to use.
        await vm.sendUserTurn(text, modality: modality, attachments: attachments)
        return true
    }

    // MARK: - Pending retry

    private var retryChatTarget: PendingRetryChatTarget {
        PendingRetryChatTarget(conversationID: currentConversationID, picker: pickerSelectedRef)
    }

    private func retryButtonTapped() {
        guard !isRetrying, !coordinatorNavigation.isOpen else { return }
        isRetrying = true
        retryRestoreFailed = false
        let target = retryChatTarget
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
        Task { await runPendingRetry(target: target) }
    }

    private func discardButtonTapped() {
        guard !isRetrying, !coordinatorNavigation.isOpen else { return }
        Task { await offerPendingRetryDiscard() }
    }

    private func discardConfirmed() {
        Task { await discardPendingRetry() }
    }

    private func discardCancelled() {
        Task { await releasePendingRetryDiscard() }
    }

    /// The one sentence for "another surface holds this recording". The holder
    /// may be the menu bar, a Shortcut host, or an attempt this app was
    /// force-quit in the middle of, so it names nobody.
    private var pendingRetryBusyMessage: String {
        String(
            localized: "pendingRetry.card.busy",
            defaultValue: "This recording is already being finished. Try again in a moment."
        , bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }

    /// True when the desk ALREADY holds what this capture produced, so the
    /// dialog must not claim the person is about to lose what they said.
    ///
    /// A `.published` Work entry means the words card is written and only a
    /// leftover is still parked — the recording, when a death landed between the
    /// stamp and the clear, or the screenshot, when the recording was retired
    /// the moment the words landed. Either way the artifact is on the desk and
    /// "it cannot be recovered" is false, in the direction that stops somebody
    /// tidying up. Every other Work entry, and every Chat entry, is the only
    /// copy of what was said, and gets the sentence that says so.
    private var pendingRetryDiscardKeepsRecording: Bool {
        guard let metadata = pendingRetryDiscard?.entry.metadata else { return false }
        return metadata.resolvedDestination == .work
            && metadata.publicationState == .published
    }

    @MainActor
    private func runPendingRetry(target: PendingRetryChatTarget) async {
        retryErrorMessage = nil
        defer { isRetrying = false }

        // ONE capture per tap, RESERVED while this surface works on it. The
        // queue is offered newest first — a person watching this card is
        // waiting on the recording they just made — and the reservation is what
        // stops the menu bar, a second window or a Shortcut host from
        // transcribing and finishing the same recording beside us. Whatever is
        // still queued keeps the card up for the next tap.
        guard let claim = await PendingRetryStore.shared.claimNext() else {
            // Nothing this surface may take. Either the queue is empty, or
            // every capture in it is reserved — by the menu bar, a Shortcut
            // host, or an attempt this app was force-quit in the middle of.
            // The refresh answers both the same way, and deliberately: a
            // capture somebody is finishing is not waiting for this person, and
            // the card that says one is comes down. It comes back on its own if
            // that holder fails — a hand-back announces itself, and a lapsed
            // reservation counts again — which is the state the card exists for.
            //
            // The busy line is for the third case: another capture became free
            // between the reservation attempt and this read, so the card is
            // still on screen and owes the tap an answer.
            await refreshPendingRetryState()
            if pendingRetryCount > 0 {
                presentRetryError(pendingRetryBusyMessage)
            }
            return
        }

        // The reservation is given back on every outcome that leaves the
        // capture waiting — a refusal, a throw, a cancellation — so the next
        // tap here or on another surface can take it immediately instead of
        // waiting out the lease.
        if await attemptPendingRetry(claim, target: target) == false {
            await PendingRetryStore.shared.release(claim)
        }
        // ONE exit for every arm above, which is why the consumption sits here:
        // the run's own re-reads are about the capture it took, and a change
        // another surface announced while `isRetrying` stood was skipped and
        // never re-posted. The verdict this run wrote is kept.
        await consumePendingRetryQueueChange(keepingVerdict: true)
    }

    /// Everything one Retry tap does with the capture it reserved.
    ///
    /// `true` means the capture is FINISHED and its entry retired; `false`
    /// means it is still waiting and the caller must hand the reservation back.
    /// Splitting the two is what keeps "who releases the reservation" a single
    /// statement in the caller rather than a duty every early return has to
    /// remember.
    @MainActor
    private func attemptPendingRetry(_ claim: PendingRetryClaim, target: PendingRetryChatTarget) async -> Bool {
        let pending = claim.entry
        let chatGateway: SettingsManager.RemoteAgentSnapshot?
        if pending.metadata.resolvedDestination == .chat {
            guard target == retryChatTarget, let gateway = await target.snapshot(),
                  !gateway.authScheme.requiresToken || gateway.token?.isEmpty == false else {
                presentRetryError(String(localized: "Couldn't send that message. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                return false
            }
            chatGateway = gateway
        } else {
            chatGateway = nil
        }

        // A Work capture whose WORDS are already parked owes the desk a write
        // and nothing else: recognition succeeded and only that write failed.
        // Everything between here and the upload — the key verdict, the staged
        // file, the provider round trip — would be spent buying an answer this
        // record already carries, and a key removed since would refuse a retry
        // that needs none. This one finishes with no network at all.
        //
        // It is also the whole of what a PICTURE-OWING entry needs. Such an
        // entry — words on the desk, recording retired, screenshot still parked
        // — is handed over with EMPTY bytes and its words, and this arm is the
        // one that finishes it: the picture is published, the words card is
        // found already standing, and the entry is cleared.
        if pending.metadata.resolvedDestination == .work,
           let parked = pending.metadata.transcript?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !parked.isEmpty {
            return await finishWorkRetry(claim, transcript: parked)
        }

        // NO BYTES and no words. The queue offers an entry with no recording
        // only when it still shelters a picture, so the debt is real and the
        // speech hop is not: staging an empty file and asking a provider to read
        // it buys a refusal for money. The desk lane publishes whatever is
        // parked and hands the entry back if that leaves nothing to write, and
        // the next claim retires an entry with neither artifact left.
        if pending.metadata.resolvedDestination == .work, pending.audioData.isEmpty {
            return await finishWorkRetry(claim, transcript: "")
        }

        // ATOMIC snapshot — (presetID, apiKey, provider, customModel,
        // customConfig) in one actor hop, mirroring `DictationService.retryLast`.
        // The old `getAPIKey()` + bare `lookup` pair both raced a concurrent
        // preset switch AND dead-ended Apple on-device / keyless custom
        // endpoints on "No STT API key set" (no key is needed for either).
        let snapshot = await SettingsManager.shared.activeSTTSnapshot()
        // The key question through `STTKeyReadiness`, which keeps the two
        // readings of a nil key apart — the Apple / keyless-endpoint arms live
        // inside its `requiresKey`, so this is one call and not three branches.
        // A nil `snapshot.apiKey` means an empty slot OR a Keychain that could
        // not answer, and this card is exactly where the difference bites: the
        // "no key set" sentence sends a user whose key is merely unreadable to a
        // settings screen where they will find it already there, while their
        // preserved recording sits behind a card that says the wrong thing about
        // why it hasn't sent. Neither arm clears `PendingRetryStore`, so the
        // words survive either way (I3, I6).
        let apiKey: String
        switch await STTKeyReadiness.resolve(
            presetID: snapshot.presetID,
            snapshotKey: snapshot.apiKey,
            provider: snapshot.provider,
            customConfig: snapshot.customConfig
        ) {
        case .ready(let key):
            apiKey = key
        case .notConfigured:
            presentRetryError(String(localized: "No STT API key set. Open Settings to add one.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
            return false
        case .unreadable:
            // Re-keyed and surfaced exactly as the STT `catch` below does it, so
            // the card explains the failure the user is looking at NOW and its
            // Troubleshoot chip points at the right code. 75 is retryable, so the
            // banner is not sticky and the Retry affordance stays live — which is
            // the honest affordance here, because an unlock makes the identical
            // bytes succeed.
            pendingRetryErrorCode = AppError.sttKeyUnreadable.errorCode
            pendingRetryIsRetryable = AppError.sttKeyUnreadable.isRetryable
            // The CAUSE LINE ONLY, not `descriptionWithRecovery`. 75's cause
            // line already carries its own remedy ("unlock it and try again") —
            // written that way for the Shortcut lane, which renders
            // `errorDescription` alone and has no second slot; `.sttMissingAPIKey`
            // (23) reads the same way. So appending `recoverySuggestion` tells
            // this user to unlock twice — and its second half ("open Conduck and
            // retry") is addressed to someone who is NOT in the app, while this
            // card is rendered inside it, beside a live Retry button. The same
            // choice the wrist makes for the same sentence, and the same one
            // `DictationService` makes on macOS.
            presentRetryError(
                AppError.sttKeyUnreadable.errorDescription ?? "",
                sticky: !AppError.sttKeyUnreadable.isRetryable
            )
            return false
        }

        // Re-materialize the preserved audio to a fresh temp URL —
        // `metadata.audioFileURL` was defer-deleted by the ORIGINAL transcribe
        // (STTClient owns that file's lifecycle), so transcribing from that
        // path again failed on EVERY Retry tap. The App-Group copy in
        // `pending.audioData` is the real payload (mirrors retryLast).
        //
        // The container is read off those bytes rather than assumed: both
        // capture lanes preserve COMPRESSED audio and `AudioCompressor` can
        // return WAV, so a fixed `.m4a` name tells a provider something untrue
        // about its own input and the stricter ones refuse it.
        let retryAudioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "conduck_retry_\(UUID().uuidString)"
                + ".\(PendingRetryAudioFile.extension(for: pending.audioData))"
            )
        do {
            try pending.audioData.write(to: retryAudioURL, options: [.atomic])
        } catch {
            presentRetryError(String(localized: "Couldn't send — try again in a minute.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
            return false
        }

        do {
            // The reservation is EXTENDED for as long as the provider is
            // working. A custom endpoint is allowed 300 s per request and is
            // attempted three times, so one Retry can outlast the ten minutes
            // the hold was granted for — and the entry's own expiry, which the
            // store waives only while a reservation is live.
            let response = try await PendingRetryLeaseRenewal.whileRenewing(claim) {
                try await STTClient.shared.transcribe(
                    audioFileURL: retryAudioURL,
                    apiKey: apiKey,
                    language: pending.metadata.preferredLanguage,
                    provider: snapshot.provider,
                    customModel: snapshot.customModel,
                    customConfig: snapshot.customConfig
                )
            }

            let recoveredTranscript = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !recoveredTranscript.isEmpty else {
                presentRetryError(String(localized: "Transcription returned empty text. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
                return false
            }

            // Work records take the desk lane and never reach a gateway from
            // this surface, so they leave here rather than falling through to
            // the converse path below. The release of the durable record is
            // theirs to decide, not this method's: it happens only on an
            // outcome that says a card now holds the words.
            if pending.metadata.resolvedDestination == .work {
                return await finishWorkRetry(claim, transcript: recoveredTranscript)
            }

            // A navigation, gateway edit or project lock while the provider
            // worked leaves this recording available for a deliberate retry.
            guard let chatGateway, let current = await target.snapshot(),
                  chatGateway.hasSameDispatchDestination(as: current),
                  retryChatTarget == target,
                  projectContext.allowsNewTurns(for: target.conversationID) else {
                presentRetryError(String(localized: "Couldn't send that message. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                return false
            }
            // The finish IS the ownership check, and it has to come FIRST. It
            // retires the entry only while this reservation still holds the
            // capture, so a false answer means another surface overtook a
            // lapsed hold and is sending — or has already sent — these very
            // words. Sending them anyway is a duplicate message the person
            // never dictated twice.
            guard await finishPendingRetry(claim) else {
                presentRetryError(pendingRetryBusyMessage)
                return false
            }
            let accepted = await sendTurn(recoveredTranscript, expectedRef: chatGateway.ref,
                                          expectedConversationID: target.conversationID, retryGateway: chatGateway)
            if !accepted {
                // Only a definitive rejection BEFORE the local append gets
                // another retry. After acceptance the thread owns recovery.
                var restored = false
                if !pending.metadata.isExpired {
                    do {
                        try await PendingRetryStore.shared.save(audioData: pending.audioData, metadata: pending.metadata)
                        restored = true
                    } catch {
                        Self.log.error("Could not restore rejected chat retry")
                    }
                }
                // The index write can fail after the recording lands. Check
                // for recovery, without extending expiry or inserting words
                // into a composer that may now belong to another thread.
                await refreshPendingRetryState()
                if !restored || pending.metadata.isExpired {
                    retryRestoreFailed = true
                } else {
                    presentRetryError(String(localized: "Couldn't send that message. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                }
            }
            return true

        } catch let error as AppError {
            let stillOwnsRetry = await PendingRetryStore.shared.updateAttempt(
                claim,
                lastErrorCode: error.errorCode
            )
            guard stillOwnsRetry else {
                // This reservation no longer holds the capture — another
                // surface overtook it while STT was suspended, or the person
                // discarded it. Whatever is queued now owns the card, so read
                // its diagnosis rather than painting this one's onto it.
                await refreshPendingRetryState()
                return false
            }
            // Re-key the card to the failure the user is looking at NOW, not the
            // one that armed the store: the Troubleshoot chip pointed at the
            // arming code, so a retry that died on a certificate opened
            // Diagnostics on the transcription outage instead. The message
            // carries cause AND remedy — this card has no second slot, and the
            // certificate verdicts keep their whole actionable half there.
            pendingRetryErrorCode = error.errorCode
            pendingRetryIsRetryable = error.isRetryable
            let message = error.descriptionWithRecovery(for: detailVM?.boundRef ?? pickerSelectedRef)
            presentRetryError(
                message.isEmpty ? String(localized: "Couldn't send — try again in a minute.", bundle: AppLocalization.bundle, locale: AppLocalization.locale) : message,  // xcstrings
                sticky: !error.isRetryable
            )
        } catch {
            if pending.metadata.resolvedDestination == .work {
                presentRetryError(String(
                    localized: "workboard.capture.retry.voice.message",
                    defaultValue: "Couldn't add this recording to Work. Try again."
                , bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            } else {
                presentRetryError(String(localized: "Couldn't send — try again in a minute.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))  // xcstrings
            }
        }
        return false
    }

    /// Everything this surface does to the desk with a recovered Work capture,
    /// and the only place it does it — reached both by a retry that had to buy
    /// its words and by one whose words were already parked.
    ///
    /// The desk decision itself is not taken here. `recover` owns it, because
    /// the question — which of a capture's three candidate ids already carries
    /// its words, and whether a card an earlier build published is standing to
    /// take them — is answered from the desk itself, which this surface has no
    /// business reading. Duplicating that decision at each surface is how one of
    /// them started resurrecting deleted cards while another dropped the words.
    ///
    /// THE WORDS ARE PARKED FIRST, before either publication. They were bought
    /// from a provider a moment ago and they exist in one place: this call's
    /// argument. A death between here and the desk write would cost them, and
    /// the retry that follows would pay for the same recognition again — so the
    /// entry takes them before anything else is attempted. Non-fatal by design:
    /// the publish proceeds on a refusal, because the words are in hand and the
    /// desk write is what the person is waiting for.
    ///
    /// It TOLERATES AN ENTRY WITH NO RECORDING. A capture whose words already
    /// landed and whose screenshot is still parked is offered with empty bytes,
    /// and everything below is exactly what it needs: the picture is published,
    /// the recovery finds the words card already standing, and the entry is
    /// cleared. There is no speech hop above it and no file to stage.
    ///
    /// The release of the durable record sits BELOW the recovery and inside the
    /// same `do`, so a store that refused the write skips it and the recording
    /// survives to be recovered again — and a non-terminal outcome keeps it too.
    /// `true` only on the terminal outcome that retired the entry, so the caller
    /// knows whether the reservation still has to go back.
    @MainActor
    private func finishWorkRetry(
        _ claim: PendingRetryClaim,
        transcript: String
    ) async -> Bool {
        let pending = claim.entry
        // Nothing reaches the desk on behalf of a capture this surface no
        // longer holds. The words may have been bought minutes ago — a
        // transcription that outlived its horizon and was overtaken — and the
        // surface that took it over is publishing them itself.
        guard await PendingRetryStore.shared.confirmOwnership(claim) else {
            presentRetryError(pendingRetryBusyMessage)
            return false
        }
        // Under the reservation, and RESTATING the verdict rather than deciding
        // it: this line learns nothing about the desk. A fresh capture reads
        // `.phaseOneFailed` and stays it; the picture-owing entry whose words
        // already landed reads `.published` and must not be talked back down to
        // "these bytes are the only copy", which is the reading that exempts an
        // entry from every clock.
        //
        // Skipped when there are no words: an entry offered with no bytes and
        // nothing recognised has none to park, and an empty transcript written
        // over the entry's own would erase words somebody already paid for.
        if !transcript.isEmpty {
            let wordsParked = await PendingRetryStore.shared.recordPublicationState(
                claim,
                transcript: transcript,
                publicationState: pending.metadata.publicationState ?? .phaseOneFailed
            )
            if !wordsParked {
                // FACT only — no transcript, no id. Not a refusal: the words are
                // in memory and the desk write below is what the person is
                // waiting for. What it costs is one more recognition if this
                // process dies in the next few lines.
                Self.log.error("Work retry words not parked")
            }
        }
        do {
            // A GigaAction capture can also carry a screenshot, and the retry
            // record holds the only copy until it lands. Publish it FIRST,
            // under an id derived from the capture's — the capture id itself
            // names the recording, and a screenshot published there is answered
            // by the recording and silently dropped. Both halves are
            // idempotent, so a capture recovered twice still has one picture.
            if let screenshot = pending.workImageData {
                // NOTHING is disposed of on the strength of a call that
                // returned: publication answers nil when the image pipeline
                // could make nothing of these bytes, having enqueued nothing at
                // all. Discarding there deletes the only copy of the picture
                // and hands the person a recovery that quietly dropped it.
                guard try await WorkVoiceScreenshotCoordinator.publish(
                    screenshot,
                    forCapture: pending.metadata.id,
                    createdAt: pending.metadata.createdAt
                ) != nil else {
                    presentRetryError(
                        AppError.workScreenshotWriteFailed.localizedDescription
                    )
                    return false
                }
                // The parked copy goes the moment the queue has TAKEN the
                // picture, under the reservation this surface already holds.
                // Left behind it is the only thing on disk still claiming this
                // entry shelters an irreplaceable image, and the expiry sweep
                // reads exactly that — so a recovery that throws below would
                // leave the capture exempt from the clock for ever.
                await PendingRetryStore.shared.discardWorkImage(claim)
            }
            let outcome = try await WorkVoiceCaptureCoordinator.recover(
                claim,
                transcript: transcript,
                // The picture this recording belongs to, read from the durable
                // record and never reconstructed from the bytes above. Those
                // bytes are gone by this line — the publication took them and
                // the discard retired the parked copy — and an entry armed
                // after the queue already held the picture never carried any.
                attachedTo: pending.metadata.workAttachedToMaterialID
            )
            guard outcome.isTerminal else {
                presentRetryError(String(
                    localized: "workboard.capture.retry.voice.message",
                    defaultValue: "Couldn't add this recording to Work. Try again."
                , bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                return false
            }
            // The card is on the desk either way, so a clear this reservation
            // can no longer make is not a failure to report — it means the
            // surface that overtook this one will retire the entry itself. The
            // count refresh inside is what the card needs regardless.
            _ = await finishPendingRetry(claim)
            if outcome.savedInAllMaterials {
                presentRetryError(WorkVoiceCaptureCoordinator.savedInAllMaterialsMessage, informational: true)
            }
            return true
        } catch {
            presentRetryError(String(
                localized: "workboard.capture.retry.voice.message",
                defaultValue: "Couldn't add this recording to Work. Try again."
            , bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            return false
        }
    }

    /// Retire the queue entry a completed capture no longer needs — exactly the
    /// one this reservation holds — and re-read the card's state from whatever
    /// is still queued. Another capture may be waiting behind this one, and its
    /// diagnosis and the new count are what the card must show next: a card
    /// that simply stayed up after a successful retry reads as a failure.
    ///
    /// `false` means the clear was REFUSED — this reservation no longer holds
    /// the capture — and it is the ownership proof every caller acts on before
    /// it hands words onward or paints success. The deferred "Recording Saved"
    /// notice is cancelled only on a true clear: it belongs to whichever surface
    /// actually retires the capture, and cancelling it here would tell the
    /// person a recording is dealt with while the surface that owns it is still
    /// working on it.
    @MainActor
    @discardableResult
    private func finishPendingRetry(_ claim: PendingRetryClaim) async -> Bool {
        let retired = await PendingRetryStore.shared.clear(claim)
        if retired {
            PendingRetryGuard.cancelDeferredNotification(for: claim.id)
        }

        pendingRetryCount = await PendingRetryStore.shared.waitingCount()
        pendingRetryErrorCode = pendingRetryCount > 0
            ? await PendingRetryStore.shared.pendingErrorCode()
            : nil
        pendingRetryIsRetryable = true
        retryErrorMessage = nil
        withAnimation { hasPendingRetry = pendingRetryCount > 0 }
        return retired
    }

    /// RESERVE the recording the Discard confirmation will be about, and only
    /// then ask the question.
    ///
    /// The reservation is the binding: it names one exact capture, it stops the
    /// menu bar or a Shortcut host taking that capture while the dialog is on
    /// screen, and it is what the confirmed delete acts on — so the recording
    /// deleted is the recording the person was looking at when they tapped.
    /// Selecting at confirmation time instead would re-answer "which capture"
    /// against a queue that may have changed under the question.
    ///
    /// A refusal deletes NOTHING and asks nothing: every waiting capture is
    /// held elsewhere, so the honest answer is the busy line and no dialog.
    @MainActor
    private func offerPendingRetryDiscard() async {
        if let stale = pendingRetryDiscard {
            // A dialog dismissed without an answer — a deep link, a scene
            // change — must not leave its reservation behind for the horizon.
            pendingRetryDiscard = nil
            await PendingRetryStore.shared.release(stale)
        }
        guard let claim = await PendingRetryStore.shared.claimNext() else {
            await refreshPendingRetryState()
            if pendingRetryCount > 0 {
                presentRetryError(pendingRetryBusyMessage)
            }
            return
        }
        guard !coordinatorNavigation.isOpen else {
            await PendingRetryStore.shared.release(claim)
            return
        }
        pendingRetryDiscard = claim
        confirmingPendingRetryDiscard = true
    }

    /// Delete exactly the capture the confirmation was raised about, at the
    /// person's explicit request, and cancel the "Recording Saved" notice that
    /// would otherwise invite them back to a retry that no longer exists.
    ///
    /// It goes through `clear(_ claim:)` rather than `clear()`: the store's
    /// discard-everything operation would also delete a capture another surface
    /// is in the middle of finishing, and the person asked to be rid of ONE
    /// recording.
    @MainActor
    private func discardPendingRetry() async {
        guard let claim = pendingRetryDiscard else { return }
        pendingRetryDiscard = nil
        let retired = await finishPendingRetry(claim)
        // The confirmation is answered either way, so a change stepped aside
        // while it stood is consumed either way. `finishPendingRetry` re-read
        // the queue for the capture it retired; this re-reads it for whatever
        // arrived meanwhile, and sits ABOVE the busy line so nothing clears it.
        await consumePendingRetryQueueChange(keepingVerdict: true)
        guard retired else {
            presentRetryError(pendingRetryBusyMessage)
            return
        }
    }

    /// Hand the reservation back untouched. Cancelling a confirmation must cost
    /// the next tap — here, in the menu bar, or in a Shortcut — nothing at all.
    @MainActor
    private func releasePendingRetryDiscard() async {
        guard let claim = pendingRetryDiscard else { return }
        pendingRetryDiscard = nil
        await PendingRetryStore.shared.release(claim)
        // The confirmation is gone, so the state that stepped a queue change
        // aside is over. Nothing here wrote a verdict — a cancelled question
        // decided nothing — so this consumption is the full re-read.
        await consumePendingRetryQueueChange(keepingVerdict: false)
    }

    /// Show the retry card's secondary error line.
    ///
    /// `sticky` keeps it up: on a terminal verdict this line IS the remedy, and
    /// the Retry button is gone, so auto-dismissing after 3.5 s would clear the
    /// only instruction on screen and leave a card that explains nothing. It
    /// clears on the next refresh, alongside the retryability flag it belongs to.
    @MainActor
    private func presentRetryError(
        _ message: String, sticky: Bool = false, informational: Bool = false
    ) {
        withAnimation {
            retryShowsStandaloneNotice = informational
            retryErrorMessage = message
        }
        guard !sticky else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if retryErrorMessage == message && !isRetrying {
                withAnimation { retryErrorMessage = nil }
            }
        }
    }
}

#Preview {
    ContentView()
}
