// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
// Conduck
// MainWindowView.swift
//
// The unified macOS shell — a single `Window("Conduck", id: "main")` modeled on
// the Claude desktop app: a `NavigationSplitView` sidebar (search field +
// conversation list + bottom identity footer) and a detail column reusing the
// conversation thread + composer. The compose action (`LeadingToolbarChrome`)
// is declared on the SIDEBAR COLUMN so it renders inside the sidebar's half of
// the title bar, flush beside the sidebar toggle; because it is a toolbar item
// rather than a sidebar row, collapsing the column never hides the way to start
// a chat — collapsed, the two merge into one glass capsule. Settings is a
// full-window MODE SWAP (`MacSettingsView`), NOT a sheet or a separate window:
// while `showingSettings` the window renders `MacSettingsView` INSTEAD OF
// `splitView`, giving the dense setup screens the whole resizable window. Evolved
// from the retired `ConversationsWindowView` — the VM-binding invariant below is
// copied VERBATIM and is load-bearing.
// Settings, guided setup and live window operations block the retained Work
// tour too, so its first-visit presentation cannot cover another task.
//
// WORK / CHATS: one persistent split view owns the window, and the two
// sections swap pixels inside its columns rather than swapping the split
// itself. Chats is the shell described above. In Work the native Chat sidebar
// collapses (`splitColumnVisibility`) and the desk's project rail owns its own
// visibility. Once visited, Work stays mounted so returning keeps its scroll
// views and cached content. Section changes suppress split layout motion; only
// the destination layers dissolve. The sidebar-region toolbar controls the rail and
// hides Chat's compose action; switching back restores the native Chat toggle
// and its remembered visibility. The window retains a principal
// item whose flexible spaces are the only thing pinning the
// Work/Chats section control to the trailing edge (see
// `gatewayToolbarContent`), and that control declared LAST on the detail side
// so nothing Chat draws can move it.
//
// FILE DROP (window-owned): the drop target spans the whole configured
// conversation pane — transcript included — because that is the target users
// actually aim at. It lives here rather than on the composer for a hard
// reason: `.onDrop` requires every provider's load to BEGIN inside the drop
// callback (retaining a provider does not extend its access window, and a
// web-page image drag is a promise), so the window resolves each item to
// durable bytes or an app-owned file copy, stamps the batch with the
// `ComposerMountIdentity` that was on screen, and parks it for that composer to
// claim. Drop state is window-scoped `@State` because `detailColumn` is a
// computed property whose composer mounts are deliberately destroyed across
// identity changes. Anything that removes the destination — a thread switch,
// the Settings mode swap, an unconfigured gateway, window close — DISCARDS the
// batch and reclaims its temp files rather than redirecting it, so a file
// dropped on one conversation never surfaces in another. The unconfigured
// branch gets no target at all: there is nothing to stage into.
//
// VM binding (LOAD-BEARING): selecting a thread binds the coordinator's
// WINDOW lane (`bindWindowViewModel` — in-memory only, never the quick-capture
// pointer). The window is the EXPLICIT surface: browsing the sidebar AND
// sending typed turns here never retarget where the next hotkey capture lands
// — the popover's quick lane (`quickViewModel` + the per-device pointer) is
// untouched by anything done in this window. The detail thread AND the
// composer therefore always operate on `coordinator.windowViewModel`, so the
// composer's text field and its mic target the SAME conversation. The
// per-device quick-capture pointer is IMPLICIT-ONLY: window/in-app turns never
// stamp it (`ConversationDetailViewModel` stamps only when a turn rides
// `stampsQuickPointer: true` — the hotkey quick-capture lane). Same id across
// lanes shares ONE registry VM, so opening the quick thread here shows the
// popover's live spinner, not a duplicate dead one.
//
// The optional Coordinator is a Chat destination. Its timeline borrows
// gateway-bound VMs from this same registry while the ordinary window draft
// stays parked. Neither its task selection nor its topic ID is a gateway or
// a reason to redirect a menu-bar capture.

import KeyboardShortcuts
import SwiftUI
import UniformTypeIdentifiers

struct MainWindowView: View {
    let coordinator: MenuBarCoordinator

    @Environment(\.workbenchDestinationIsActive) private var workbenchDestinationIsActive
    @Environment(\.personalWorkbenchModel) private var personalWorkbenchModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The window's open thread and its Work project standing — ONE instance,
    /// outside the thread's `.id` boundary (see `ConversationProjectContext`).
    @State private var projectContext = ConversationProjectContext()

    @State private var selectedConversationID: UUID?
    @State private var coordinatorNavigation = CoordinatorNavigation()
    @State private var coordinatorVisibilityOwnerID = UUID()
    @State private var coordinatorScreenshot: Data?
    /// Only the first window appearance can honor the launch preference.
    /// A deep link, a hand-picked destination or an engaged composer wins
    /// even if the Pro entitlement check is still suspended.
    @State private var mayOpenCoordinatorOnLaunch = true
    /// Session-local gateway-picker selection for the NEXT new macOS
    /// conversation. Seeded by `NewChatGatewaySeed` (the gateway the last chat was
    /// started on, else the persisted default); the picker drives it AND writes
    /// through to `coordinator.pendingNewConversationRef` so the next minted
    /// conversation actually binds to the chosen gateway.
    @State private var selectedRef: RemoteAgentRef = .builtin(Constants.remoteAgentDefaultBackendDefault)
    /// True once the user has picked a gateway BY HAND for the chat currently
    /// being composed. It makes that choice outrank the persisted Settings
    /// default in `refreshConfiguredBackends()` until the chat is minted or the
    /// user starts another one — without it, a refresh still suspended from
    /// `startNewConversation()` resumes and silently reinstates the default,
    /// which is both the title-bar flicker and a re-aim of the ref the next send
    /// seals (`MessageComposerBar`'s new-chat dispatch reads `selectedRef`).
    @State private var userPickedRefForNewChat = false
    /// Raised by either composer while staging or dispatch owns its target.
    /// Opening Coordinator then would destroy a mount with live file tiles.
    @State private var newChatGatewaySelectionLocked = false
    /// The fully-configured gateway refs (token + url): built-ins first, then
    /// customs. The gateway picker renders only when this has ≥2 entries AND no
    /// conversation is active (new/empty).
    @State private var configuredRefs: [RemoteAgentRef] = []
    /// Cached custom roster, for resolving picker labels without an actor hop.
    @State private var customGateways: [CustomGateway] = []
    /// The default-gateway statement for THIS Mac, recomputed from the same
    /// `newChatPickerSnapshot` turn the picker seed already takes — one actor turn,
    /// one answer, so the banner and the title-bar pill can never describe
    /// different rosters. nil = nothing honest to say.
    ///
    /// Twin of `ContentView.defaultGatewayNotice`; the two must not drift, the same
    /// way `refreshConfiguredBackends()` and `ContentView.refreshGatewayRoster()`
    /// must not.
    @State private var defaultGatewayNotice: DefaultGatewayNotice?
    /// The notice the user waved off THIS SESSION, keyed to what it was ABOUT
    /// (`.noDefaultChosen`) rather than to a bare Bool, so a later notice of a
    /// different kind still speaks up. Session-scoped on purpose: persisting a
    /// dismissal would need a storage key for a state that fixes itself the moment
    /// the user acts.
    @State private var dismissedGatewayNoticeKey: DefaultGatewayNotice.DismissalKey?
    /// New-chat empty-mascot pose. Drawn once at `@State` creation (NOT in
    /// `.onAppear`, which SwiftUI re-fires) so it stays stable across re-render.
    @State private var hostMascot = MascotShuffleBag.next()

    /// The sidebar footer's Retina app icon, resolved once at `@State` creation.
    /// `highResAppIcon` copies an `NSImage` and resizes the copy on every call,
    /// and this view's body is the WHOLE window: it re-runs on every sidebar
    /// collapse/expand frame-starting state write, every search keystroke and
    /// every section switch. `NSApp.applicationIconImage` is never reassigned at
    /// runtime, so there is nothing to invalidate the cached copy.

    /// Whether this window is the active one. macOS has no `scenePhase`
    /// transition for "the window came forward", so this is what the presence
    /// dot's foreground arm rides — the Mac twin of the iOS
    /// `.onChange(of: scenePhase)` observe in `ContentView`.
    @Environment(\.appearsActive) private var appearsActive

    /// Sidebar search text. Owned here (NOT by `ConversationListView`'s native
    /// `.searchable`, which iOS forces into the nav-bar area rather than inline
    /// in the column) and passed down via `externalSearchText` so the custom
    /// `SidebarSearchField` at the top of the sidebar drives the list filter.
    @State private var sidebarSearch = ""

    /// Trigger for the Delete-All confirmation alert, flipped by this window's
    /// toolbar trash and handed to `ConversationListView` as
    /// `externalDeleteAllConfirmation` — the alert (and the view model its
    /// action needs) lives down there; only the trigger is owned here.
    @State private var showDeleteAllConfirmation = false

    /// Mirror of the sidebar list's non-empty state, fed by
    /// `onConversationsEmptyChanged` — the same gate the iOS toolbar trash
    /// applies, needed up here because the trash is a column-level item.
    @State private var sidebarHasConversations = false

    /// CHAT's split-view column visibility, bound so the toolbar can OBSERVE
    /// the sidebar state: a column-level item survives collapse on macOS (that
    /// is why compose lives at column level), so hiding the Delete-All trash in
    /// the collapsed bar needs an explicit gate, not the platform's unmount.
    /// `.automatic` = the system's own default, sidebar shown.
    ///
    /// Chat's alone: Work's project rail lives inside its own workspace.
    /// `splitColumnVisibility` forces the native column collapsed the whole time
    /// Work is active, and this holds what Chat is restored to on the way back,
    /// so a column the user collapsed BY HAND survives a round trip through Work.
    @State private var chatColumnVisibility: NavigationSplitViewVisibility = .automatic

    /// Mount lazily on the first visit, then retain the desk for this window.
    /// The first activation waits one update before dissolving in; later visits
    /// reuse its scroll views, thumbnails and conversation composer immediately.
    /// Never reset this latch on departure: timed teardown makes every return
    /// repeat first-appearance work and loses view-owned scroll state.
    @State private var workLayerIsReady = false
    @State private var workVisibilityOwnerID = UUID()
    private static let workLayerIdentity = "workbench.destination.work"

    /// The Settings modal. Triggered by the footer menu, ⌘,, the
    /// `.openSettingsWindow` bus, and the menu-bar "Settings…" item (via the
    /// coordinator's `pendingShowSettings` flag for the window-was-closed case).
    @State private var showingSettings = false

    /// Set for exactly ONE `showingSettings` transition: the close that
    /// `leaveSettingsForConversationAction()` performs because a NEWER, explicit
    /// conversation action arrived (a reply notification's deep link, ⌘N).
    ///
    /// The state reaction below collects a deferred gateway fix route on every
    /// close, which is what makes that collection total. But a route describes a
    /// STATE ("your default needs setup"), not an appointment, while the deep link
    /// is a fresh, explicit request for specific content — so on that one
    /// transition the route must not be cashed in, or Settings re-presents on top
    /// of the thread the user just asked for. The route stays ARMED: it is skipped,
    /// never spent, and lands on the next ordinary close (Done) or the next
    /// `.openGatewayFixRoute` post.
    ///
    /// A one-shot flag rather than a second close path, so totality survives: any
    /// close that does not set it still collects by default.
    @State private var settingsClosedForConversationAction = false
    /// Backing VM for the Settings sheet — one instance for the window's
    /// lifetime so its live edits/pills are coherent (NOT re-minted per open).
    @State private var settingsVM = SettingsViewModel()

    /// The WINDOW's OWN in-app recorder — independent of the popover's
    /// `coordinator.dictationService`. Host-owned exactly like iOS `ContentView`'s
    /// `InAppAudioRecorder`: isolating it keeps the composer mic from tripping
    /// `MenuBarController`'s state observer (which auto-opens the headless
    /// popover) and from sharing the menu-bar's recording timer. Driving the
    /// composer off THIS (not a shared `DictationService` transcript closure)
    /// is the fix for the dropped-transcript race — the transcript now lands in
    /// `composerDraft`, which both composer mounts bind to.
    @State private var windowRecorder = InAppAudioRecorder()
    /// Host-owned composer draft — the SINGLE source of truth both
    /// `MessageComposerBar` mounts (new-chat + active-chat) bind to, so a spoken
    /// transcript appended here lands in the visible field no matter which mount
    /// is on screen (mirrors `ContentView.composerDraft`).
    @State private var composerDraft = ""
    /// Contextual recovery offered after a GENUINE voice hard failure (language
    /// unsupported on-device / model self-heal couldn't complete). nil = none on
    /// screen. The missing-model case self-heals upstream in `InAppAudioRecorder`,
    /// so this is the user-tapped forward path for residual hard failures (never
    /// an automatic teleport). Bound by BOTH composer mounts (new-chat + active).
    @State private var voiceRecovery: VoiceRecoveryOption? = nil
    /// When non-nil the Settings screen opens directly on this category — used by
    /// the mic-gate redirect to land on Voice, and by the gateway fix route to
    /// land on Personal AI. Reset to nil on dismiss so a normal ⌘, open still
    /// starts on General.
    ///
    /// A ONE-SHOT REQUEST SLOT: `MacSettingsView` holds it as a binding and empties
    /// it as soon as it has applied the category, so writing the same category
    /// twice in a row is two deliveries rather than one silent no-op.
    @State private var settingsInitialCategory: MacSettingsView.Category?

    /// When non-nil, the Diagnostics category opens focused on this failure — set
    /// by the menu-bar popover's Troubleshoot hand-off, alongside
    /// `settingsInitialCategory`. Reset to nil on every Settings exit so a stale
    /// focus can't leak into an unrelated Diagnostics open. Unlike the category
    /// slot it is not emptied on delivery: a focus carries a ref AND a code, so a
    /// repeat hand-off for a different failure is already a change.
    @State private var settingsInitialFocus: DiagnosticsFocus?

    /// Guided gateway-setup presentation, owned HERE at the window root so it can be
    /// a TRUE full-window overlay (a macOS `.sheet` is always an inset panel — the
    /// founder's "still not full screen" complaint). Threaded into `MacSettingsView`
    /// → `MacPersonalAICategory`, which triggers it.
    @State private var guidedHost = GuidedGatewayHostState()

    // MARK: - Pane-wide file drop
    //
    // The WINDOW owns the drop target because the useful target is the whole
    // conversation pane, and staging lives in the composer at the bottom of it.
    // Every provider's load must BEGIN inside the drop callback (retaining a
    // provider does not extend its access window, and a web-page image drag is
    // a promise that may not have materialised yet), so the window resolves
    // each item to durable bytes/files, stamps the batch with the mount that
    // was on screen, and parks it for that composer to claim.
    //
    // These live at window scope, NOT inside `detailColumn` — that is a
    // computed property, and its composer mounts are deliberately destroyed
    // across identity changes.

    /// Loads still in flight for the current drop. Object identity is the
    /// generation guard: cancelling it makes every late callback a no-op.
    @State private var dropSession: DropSession<ResolvedDropItem>?
    /// Retained so a still-running load can be cancelled on teardown.
    @State private var dropLoadProgresses: [Progress] = []
    /// Watchdogs that fail a slot whose provider never calls back.
    @State private var dropTimeoutTasks: [Task<Void, Never>] = []
    /// Resolved and waiting for its stamped composer to claim it.
    @State private var pendingDropBatch: PendingDropBatch?
    @State private var isDropTargeted = false
    /// Which composer, if any, is mid-dispatch. Identity-tagged so a mount
    /// swap cannot leave a stale raised flag.
    @State private var composerDispatching: ComposerMountIdentity?

    /// The new-chat gateway is pinned while EITHER the composer holds staging
    /// or the window is still resolving a drop. A drop that resolves after the
    /// user switched gateways would otherwise stage against a server the file
    /// was never destined for.
    /// Spans resolving AND parked-but-unclaimed: for a VM-less new chat the
    /// drain resolves the gateway from the LIVE `selectedRef`, so releasing the
    /// lock the moment a batch is parked would let a remote settings sync
    /// overwrite it and upload the file to a gateway it was never destined for.
    private var gatewaySelectionLocked: Bool {
        newChatGatewaySelectionLocked || isDropResolving
    }

    /// True from the moment a drop is ACCEPTED until its composer has claimed
    /// it. The composer's own loading counters cannot see this window, so
    /// without it a fast Send between drop and drain would ship the turn
    /// without the file and leave the tile stranded for the next one.
    private var isDropResolving: Bool {
        dropSession != nil || pendingDropBatch != nil
    }

    /// How many items the in-flight drop is carrying, so the composer can show
    /// that many loading tiles. Without them Send simply goes dead for as long
    /// as the slowest item takes (up to the watchdog) with an empty strip and
    /// nothing on screen accounting for it.
    private var resolvingDropCount: Int {
        dropSession?.providerCount ?? pendingDropBatch?.items.count ?? 0
    }

    /// Whether a drop released right now would be taken. The HIGHLIGHT reads
    /// this too: `isTargeted` is pure hover, so painting the full "Drop files
    /// to attach" affordance for a drag that will then be refused tells the
    /// user the opposite of the truth.
    ///
    /// Dispatch is compared against the CURRENT mount, not merely non-nil —
    /// a send still settling in the conversation you just left says nothing
    /// about whether the one you are looking at can take a file.
    private var canAcceptDropNow: Bool {
        chatDestinationIsActive && !showingSettings && !coordinatorNavigation.isOpen && ComposerDropRouting.canAcceptDrop(
            hasActiveSession: dropSession != nil,
            hasParkedBatch: pendingDropBatch != nil,
            isDispatching: composerDispatching == currentMountIdentity
        )
    }

    /// The narrowest either column can ever be. The sidebar declares it below;
    /// the detail column is never narrower than 560pt (the scene's 880pt minimum
    /// width less the sidebar's 320pt maximum), so ONE conservative number
    /// governs both floors and cannot drift out of step with the declaration.
    private static let columnMinWidth: CGFloat = 260
    private static let sidebarIdealWidth: CGFloat = 280
    private static let sidebarMaxWidth: CGFloat = 320

    /// The two-column shell, split from `body`'s event-modifier chain so the
    /// column builders type-check independently (keeps SourceKit within budget).
    @ViewBuilder
    private var splitView: some View {
        if let personalWorkbenchModel {
            persistentSplitView
                .modifier(workboardExperience(for: personalWorkbenchModel).presentationModifier)
                // AFTER the presentation chain, never before it: an environment
                // value reaches descendants only, and the tour blocker inside
                // that modifier must see the flag or it tours over the
                // connect-your-AI state on an unconfigured Mac.
                .environment(\.workDeskCanSendAnywhere, coordinator.hasAnyConfiguredGateway)
        } else {
            persistentSplitView
        }
    }

    /// One native split-view instance owns the window for its entire lifetime.
    /// Work and Chat swap pixels inside its two columns, never the split view,
    /// so the divider, system sidebar toggle, and measured Chat toolbar slots do
    /// not acquire a new AppKit identity when the section picker changes.
    private var persistentSplitView: some View {
        // The native split still owns column sizing and the user's sidebar
        // toggle. Only a section change suppresses its layout animation: Work
        // should dissolve at the final width when the two destinations have
        // different remembered sidebar visibility.
        NavigationSplitView(columnVisibility: splitColumnVisibility) {
            // WHY a width floor on the column CONTENT as well as the column
            // width: each `NavigationSplitView` column is hosted in its OWN
            // `NSHostingView`, which measures the column's minimum size by
            // proposing ZERO width — a width this window can never actually
            // give it. A `Text` carrying `.fixedSize(horizontal: false,
            // vertical: true)` answers that probe with the height of its string
            // set ONE CHARACTER PER LINE (measured: the unconfigured empty
            // state's 94-character paragraph reports 1155pt, the whole empty
            // state 1347pt, the sidebar with the iCloud banner drawn 969pt).
            // AppKit turns that into a hard minimum height on the split view,
            // which is then laid out taller than the window and centred in it —
            // search field above the title bar, Settings footer below the bottom
            // edge (measured in-app: a 949pt window carrying a 1399pt split
            // group). Declaring the width the column will really have makes the
            // probe measure what the user actually sees: 1347 → 289 (detail),
            // 969 → 228 (sidebar), with pixel-identical rendering at every
            // window size the user can produce, because the floor is below both
            // columns' real minimum widths and therefore never binding.
            //
            // The trap only bites OUTSIDE a scroll container — a `ScrollView`
            // does not propagate its content's minimum height, which is why the
            // ~17 `.fixedSize(horizontal: false, vertical: true)` calls inside
            // the thread transcript are harmless. `ConduckApp`'s scene root
            // already does exactly this one level up with `.frame(minWidth:)`,
            // which is why the full-window Settings mode swap — hosted directly
            // under that frame rather than in a column — never sees this, and
            // `MacSettingsView` needs no floor of its own (a plain `HStack`,
            // every detail category scroll-contained).
            mountedSidebarDestinations
                .frame(minWidth: Self.columnMinWidth)
                .navigationSplitViewColumnWidth(
                    min: Self.columnMinWidth,
                    ideal: Self.sidebarIdealWidth,
                    max: Self.sidebarMaxWidth
                )
                // Compose is declared on the SIDEBAR COLUMN, not on the split
                // view: that is the only way it enters the toolbar's sidebar
                // region — the half bounded by the tracking separator at the
                // column divider — so it renders INSIDE the sidebar, flush
                // beside the toggle, instead of stranded past the divider.
                // Being a toolbar item rather than a sidebar row is also what
                // keeps it alive when the column collapses, where the two merge
                // into one glass capsule. `LeadingToolbarChrome` owns the
                // placement (it differs by platform) and is shared with the
                // iPad split view, which attaches it to BOTH of its columns —
                // one per sidebar state — because an iPadOS sidebar bar does not
                // outlive its column the way this one does. Three call sites in
                // all, each correct only where it stands; moving any of them
                // breaks the surface it serves. The measurements are in that
                // file's header.
                .toolbar {
                    if chatDestinationIsActive {
                        // Delete-All ahead of compose: within the sidebar region a
                        // column-level item renders in declaration order, so this
                        // is the one attachment that puts the destructive control
                        // LEFT of the compose→toggle pair (a content-declared item
                        // lands between them, and `.navigation` leaves the region
                        // entirely for the detail side — both screenshot-measured,
                        // macOS 26.5, 2026-08-24). The flexible spacer pushes
                        // compose+toggle back against the divider and opens the gap
                        // that keeps trash from reading as one cluster with them —
                        // the iPad sidebar bar's leading-trash arrangement. The
                        // trigger and the empty-gate state both live in
                        // `ConversationListView` (it owns the list view model), fed
                        // through `externalDeleteAllConfirmation` /
                        // `onConversationsEmptyChanged` at the `sidebar` call site.
                        //
                        // The visibility gate is EXPLICIT because a column-level
                        // item outlives the collapsed column on macOS (compose
                        // relies on exactly that): founder-decided, the collapsed
                        // bar shows no Delete-All at all — a destructive bulk
                        // action stays with the list it destroys, like the iPad
                        // sidebar bar, while compose+toggle keep their two
                        // collapsed capsules. Work supplies project navigation
                        // in this column, so Chat actions stay gated to Chats.
                        if sidebarHasConversations && effectiveColumnVisibility != .detailOnly {
                            ToolbarItem(placement: .primaryAction) {
                                Button(role: .destructive) {
                                    guard chatDestinationIsActive, !coordinatorNavigation.isLocked else { return }
                                    showDeleteAllConfirmation = true
                                } label: {
                                    Label(String(localized: "Delete All", bundle: AppLocalization.bundle, locale: AppLocalization.locale), systemImage: "trash")
                                }
                                .disabled(coordinatorNavigation.isLocked)
                                .help(String(localized: LocalizedStringResource(
                                    "conversations.deleteAll.help",
                                    defaultValue: "Delete all conversations"
                                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
                                .accessibilityIdentifier("toolbar.deleteAll")  // stable QA target (non-localized)
                            }
                            ToolbarSpacer(.flexible, placement: .primaryAction)
                        }
                        LeadingToolbarChrome(column: .sidebar) {
                            guard chatDestinationIsActive else { return }
                            startNewConversation()
                        }
                    }
                }
        } detail: {
            mountedDetailDestinations
                .frame(minWidth: Self.columnMinWidth)
        }
        .toolbar {
            // One centered identity slot shared by Chat's gateway and Work's title.
            ToolbarItem(placement: .principal) {
                gatewayToolbarContent
            }
            // macOS 26 wraps a toolbar item's content in ONE shared Liquid Glass
            // capsule. Clone is now folded into the single gateway pill (the name
            // pill itself becomes the tappable Clone control when eligible), so
            // there's exactly one control here — but it already draws its own pill
            // via `gatewayPillBackground`. Suppress the system glass so that pill
            // isn't double-wrapped.
            .sharedBackgroundVisibility(.hidden)
        }
        .transaction(value: workDestinationIsActive) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .task(id: workDestinationIsActive) {
            guard workDestinationIsActive else { return }
            workLayerIsReady = true
        }
    }

    private func workbenchSectionPicker(
        for model: PersonalWorkbenchModel
    ) -> some View {
        WorkbenchSectionControl(
            selection: Binding(
                get: { model.router.destination },
                set: { model.router.selectDestination($0) }
            )
        )
    }

    private var workDestinationIsActive: Bool {
        personalWorkbenchModel?.router.destination == .work
    }

    /// Both destinations use the same native sidebar and resize handle, with
    /// independently remembered visibility. Work's state also lets Cmd+F reveal
    /// the real column before its shared search field takes focus.
    private var effectiveColumnVisibility: NavigationSplitViewVisibility {
        if workDestinationIsActive, let personalWorkbenchModel {
            return personalWorkbenchModel.workboardViewModel.deskWorkspace.showsSidebar ? .all : .detailOnly
        }
        return chatColumnVisibility
    }

    private var splitColumnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { effectiveColumnVisibility },
            set: { newValue in
                if workDestinationIsActive, let personalWorkbenchModel {
                    personalWorkbenchModel.workboardViewModel.deskWorkspace.showsSidebar = newValue != .detailOnly
                } else {
                    chatColumnVisibility = newValue
                }
            }
        )
    }

    /// The first visit mounts at zero opacity before the task opens the fade.
    /// Thereafter the retained layer follows the destination in the same update
    /// as Chat, including rapid reversals. Interaction always follows the live
    /// destination, never the first-mount latch.
    private var workLayerIsShowing: Bool {
        workDestinationIsActive && workLayerIsReady
    }

    private var chatLayerIsShowing: Bool {
        !workLayerIsShowing
    }

    private var chatDestinationIsActive: Bool {
        !workDestinationIsActive
    }

    private var mountsWorkLayer: Bool {
        workDestinationIsActive || workLayerIsReady
    }

    private func workboardExperience(
        for model: PersonalWorkbenchModel
    ) -> WorkboardExperience {
        WorkboardExperience(
            viewModel: model.workboardViewModel,
            isActive: workDestinationIsActive,
            reduceMotion: reduceMotion
        )
    }

    /// One full-height native sidebar and one Settings footer serve both
    /// destinations. Retain each navigation layer's search and scroll position,
    /// and silence the hidden layer exactly as the detail side does.
    private var mountedSidebarDestinations: some View {
        VStack(spacing: 0) {
            ZStack {
                sidebar
                    .environment(\.workbenchDestinationIsActive, chatDestinationIsActive)
                    .workbenchDestinationLayer(
                        isActive: chatDestinationIsActive,
                        isVisible: chatLayerIsShowing,
                        reduceMotion: reduceMotion
                    )
                if let personalWorkbenchModel, mountsWorkLayer {
                    WorkDeskSidebarView(viewModel: personalWorkbenchModel.workboardViewModel)
                        .environment(\.workbenchDestinationIsActive, workDestinationIsActive)
                        .workbenchDestinationLayer(
                            isActive: workDestinationIsActive,
                            isVisible: workLayerIsShowing,
                            reduceMotion: reduceMotion
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            identityFooter
        }
    }

    @ViewBuilder
    private var mountedDetailDestinations: some View {
        ZStack {
            detailColumn
                .environment(\.workbenchDestinationIsActive, chatDestinationIsActive)
                .workbenchDestinationLayer(
                    isActive: chatDestinationIsActive,
                    isVisible: chatLayerIsShowing,
                    reduceMotion: reduceMotion
                )

            if let personalWorkbenchModel {
                if mountsWorkLayer {
                    workboardExperience(for: personalWorkbenchModel).detailColumn
                        // Same flag and same door as this window's Chats empty
                        // state: Work with no gateway is the identical situation.
                        .environment(\.workDeskCanSendAnywhere, coordinator.hasAnyConfiguredGateway)
                        .environment(\.workDeskConnectAI, openGuidedSetupFromEmptyState)
                        .environment(\.workDeskConversationResolver, workConversationResolver)
                        .environment(\.workDeskSidebarIsHosted, true)
                        .environment(\.workDeskNavigationIsExternal, true)
                        .environment(\.workbenchDestinationIsActive, workDestinationIsActive)
                        .workbenchDestinationLayer(
                            isActive: workDestinationIsActive,
                            isVisible: workLayerIsShowing,
                            reduceMotion: reduceMotion
                        )
                        .id(Self.workLayerIdentity)
                }

                // The section switch belongs to this persistent split rather
                // than the outer workbench host: it stays mounted in exactly one
                // detail-side slot while Work / Chats change, and disappears
                // with the split when full-window Settings replaces it.
                //
                // WHY a zero-size host declared LAST rather than a
                // `ToolbarItem` on the split view itself: toolbar items are
                // collected in view-tree order, and an item declared on the
                // split view lands BEFORE anything Chat's own tree declares —
                // which puts Chat's conditional Copy-conversation button to the
                // RIGHT of this control and drags it 45pt sideways every time
                // that button comes or goes. Declared here, after the Chat
                // layer, this is the trailing-most item in the content region
                // and nothing Chat does can move it. Measured, macOS 26.5,
                // 900pt window: x 732–892 in BOTH sections, one item identity
                // across the switch.
                Color.clear
                    .frame(width: 0, height: 0)
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            workbenchSectionPicker(for: personalWorkbenchModel)
                        }
                        // The control draws one continuous filled container
                        // itself. Suppress AppKit's extra glass capsule around
                        // that container.
                        .sharedBackgroundVisibility(.hidden)
                    }
            }
        }
    }

    /// Explicit conversation requests (deep links and the app's New command)
    /// reveal Chats. Work's toolbar has no conversation action of its own.
    private func activateChatsForToolbarAction() {
        personalWorkbenchModel?.router.destination = .chats
    }

    /// The window's visual and lifecycle stack is intentionally separated from
    /// its notification routing. Keeping both in one modifier expression pushes
    /// Swift's type checker past its practical limit as routing surfaces grow.
    private var windowLifecycleContent: some View {
        Group {
            if showingSettings {
                // Full-window mode swap: Settings REPLACES the conversation split
                // view (not a sheet), so the dense setup screens get the whole
                // resizable window. `onDone` returns + clears the deep-link slot
                // (replaces the old `.sheet(onDismiss:)` reset).
                MacSettingsView(
                    viewModel: settingsVM,
                    initialCategory: $settingsInitialCategory,
                    initialFocus: settingsInitialFocus,
                    onDone: {
                        // Clearing `showingSettings` is ALL this has to do about a
                        // deferred gateway fix route: the `.onChange(of:
                        // showingSettings)` reaction below re-runs the claim on
                        // every close, this one included. Nothing to add here.
                        showingSettings = false
                        settingsInitialCategory = nil
                        settingsInitialFocus = nil
                    },
                    guidedHost: $guidedHost
                )
            } else {
                splitView
            }
        }
        // Drop the "Conduck" window title in BOTH modes: Settings REPLACES the
        // split view, so a removal scoped to the split view would let the title
        // reappear there. Window menu name stays. macOS 15+.
        .toolbar(removing: .title)
        .background {
            LinearGradient(
                colors: [AppColors.gradientStart, AppColors.gradientEnd],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
        }
        // TRUE full-window guided gateway-setup overlay (replaces the old inset
        // macOS `.sheet`): covers the entire window content — sidebar, Done, the
        // lot — since `GuidedGatewaySetupView` paints its own gradient + ignores
        // safe areas. iOS/iPad keep `.fullScreenCover`; this is the macOS path.
        .overlay {
            if let presentation = guidedHost.presentation {
                GuidedGatewaySetupView(
                    viewModel: settingsVM,
                    initialPath: presentation.initialPath,
                    onDismiss: { guidedHost.dismiss() },
                    // Primer "Set up manually" → the Personal AI list. Ensure
                    // Settings is open (so `MacPersonalAICategory` is mounted), then
                    // dismiss the overlay onto it. The guided lanes carry no manual escape.
                    onPrimerManual: {
                        if !showingSettings {
                            settingsInitialCategory = .personalAI
                            showingSettings = true
                        }
                        guidedHost.dismiss()
                    },
                    showPrimer: !SettingsManager.hasSeenGatewayPrimer() && !settingsVM.hasAnyConfiguredRemoteAgent,
                    customLaneAvailable: settingsVM.canAddConfiguredGateway
                )
                .transition(.opacity)
                .zIndex(1)
            }
        }
        #if DEBUG
        // DEBUG-only so a clean Release build omits the modifier entirely; the
        // inset is empty (layout-neutral) until `-ConduckQAMode` flips `isActive`.
        .safeAreaInset(edge: .top) {
            if QAMode.showsBanner {
                QABanner()
            }
        }
        #endif
        .preferredColorScheme(.dark)
        .onChange(of: selectedConversationID) { _, newID in
            // Explicit thread switch (sidebar tap / New / deep-link): cancel any
            // in-flight window capture so a late transcript can't append to the
            // WRONG thread, and drop a half-entered draft. Mirrors iOS's
            // `currentConversationID` clear, plus the macOS-only capture cancel
            // (the natural new→active mint does NOT change `selectedConversationID`,
            // so it's exempt — the draft Send already cleared survives the swap).
            cancelWindowCapture()
            // Stale voice error/recovery shouldn't follow a thread switch.
            // `cancelWindowCapture` only handles `.recording`/`.processing`, so the
            // `.error` banner needs an explicit clear.
            windowRecorder.dismissError()
            voiceRecovery = nil
            composerDraft = ""
            if let id = newID { coordinator.openConversation(id) }
        }
        // Opening the full-window settings overlay leaves the chat — clear the
        // transient composer feedback so a stale banner isn't waiting on return.
        //
        // CLOSING it is where a deferred gateway fix route gets collected. A route
        // that arrived while Settings was up was left ARMED, not spent — the
        // presentation guard in `consumeGatewayFixRoute` refuses to tear down a
        // mounted editor — so something has to re-run the claim once the surface is
        // gone. It rides the STATE CHANGE rather than any one close path because
        // this window has several: Done clears the flag in `onDone`, while a reply
        // deep-link and ⌘N clear it through `leaveSettingsForConversationAction()`
        // — and the next one added will not remember to call anything. Reacting to
        // the flag covers all of them by construction. The claim is one-shot, so
        // an unarmed route is a no-op, and this is the root's ONLY re-consume
        // site — a second one is the drift this arrangement exists to end. iOS
        // needs no twin reaction: its Settings surface is a sheet/cover whose
        // `onDismiss` (`ContentView.handleSettingsDismiss()`) fires on every exit.
        //
        // ONE transition is skipped, and skipping is not spending: a close caused
        // by a NEWER conversation action leaves the route armed for the next
        // ordinary close. Collecting there would replace the very thread the user
        // just tapped a notification to reach. See
        // `settingsClosedForConversationAction`; `ContentView.handleDeepLink` is
        // the iOS twin.
        .onChange(of: showingSettings) { _, shown in
            if shown {
                cancelWindowCapture()
                windowRecorder.dismissError()
                voiceRecovery = nil
                // Settings REPLACES the split view without unmounting this root,
                // so no `onDisappear` fires for the pane. The composer that
                // would claim a drop is gone; discard rather than strand.
                cancelDropWork()
            } else {
                Task { await refreshConfiguredBackends() }
                if settingsClosedForConversationAction {
                    settingsClosedForConversationAction = false
                } else {
                    consumeGatewayFixRoute()
                }
            }
        }
        // The destination a drop was stamped for has gone away. Discard it —
        // never redirect, or a file dropped on one thread surfaces in another.
        .onChange(of: currentMountIdentity) { _, _ in
            cancelDropWork()
        }
        .onChange(of: workbenchDestinationIsActive) { _, isActive in
            guard !isActive else { return }
            // Work replaces the visible pixels without unmounting this Chat
            // root. Stop only transient work that could complete into a hidden
            // composer; the draft and already-staged attachments deliberately
            // remain intact for the return to Chats.
            cancelWindowCapture()
            windowRecorder.dismissError()
            voiceRecovery = nil
            cancelDropWork()
        }
        // Presence dot lifecycle. On the host body, NOT inside the `ToolbarItem`
        // — a `.task` attached to toolbar content is not reliably run. `id:`
        // re-fires whenever the reported ref changes (sidebar switch, picker
        // move); the monitor's own reuse rule — a verdict that is still fresh
        // AND was built from the same gateway config — is what keeps rapid
        // switching from hammering the user's server, so this side stays a plain
        // "tell it what is on screen". Twin of `ContentView`'s `.task(id: presenceRef)`.
        .task(id: presenceRef) {
            if let ref = presenceRef { GatewayPresenceMonitor.shared.observe(ref) }
        }
        // The Mac's foreground arm. There is no `scenePhase` transition for a
        // window coming forward, so activation is the signal: the gateway or the
        // network may have moved while the window sat behind something else.
        // Asking is not probing — the monitor reuses the verdict it has when that
        // verdict is fresh AND the gateway's config is unchanged, so clicking
        // back into a window you left a moment ago does not flicker the dot. A
        // real absence, or a gateway the user edited, does re-probe.
        .onChange(of: appearsActive) { _, isActive in
            guard isActive else { return }
            if let ref = presenceRef { GatewayPresenceMonitor.shared.observe(ref) }
            Task { await coordinatorNavigation.refresh() }
        }
        .onAppear { onAppear() }
        // The coordinator's seed can land AFTER this view appears — its first
        // refresh is an actor hop, and nothing orders it against window mount. The
        // `onAppear` adoption alone would then copy the compiled-in default to
        // itself and the composer could still be live holding it. Adopting on
        // change too closes that structurally rather than by timing.
        .onChange(of: coordinator.newChatSeedRef) { _, _ in
            adoptCoordinatorNewChatSeed()
        }
        .onDisappear {
            // Window closing — stop any in-flight capture so it can't outlive the
            // UI that owns it.
            mayOpenCoordinatorOnLaunch = false
            coordinatorScreenshot = nil
            cancelWindowCapture()
            cancelDropWork()
        }
    }

    var body: some View {
        windowLifecycleContent
        .projectContextRefresh(
            projectContext,
            conversationID: coordinator.windowViewModel?.conversationID,
            sendError: coordinator.windowViewModel?.sendError
        )
        .appReviewBusy(showingSettings || guidedHost.presentation != nil || coordinatorScreenshot != nil
            || showDeleteAllConfirmation || !sidebarSearch.isEmpty
            || coordinator.dictationService.state == .recording
            || coordinator.dictationService.state == .processing)
        .workboardTutorialBusy(
            session: personalWorkbenchModel?.workboardViewModel.tutorialSession,
            isBlocking: showingSettings || guidedHost.presentation != nil
                || showDeleteAllConfirmation || isDropResolving || isDropTargeted
                || coordinator.dictationService.state == .recording
                || coordinator.dictationService.state == .processing,
            blocksAutomatic: !sidebarSearch.isEmpty
        )
        .onReceive(NotificationCenter.default.publisher(for: .openConversationDeepLink)) { note in
            activateChatsForToolbarAction()
            consumeConversationDeepLink(note)
        }
        // The landing half of the headless one-tap fix. `ConduckApp` opens this
        // window when the route arrives while it is closed, and by contract it
        // must NOT call `consume()` — the flag has to survive until a root that
        // can actually show Settings reads it. This view is that root on macOS;
        // the cold-launch/window-reopen arm lives in `onAppear()`.
        .onReceive(NotificationCenter.default.publisher(for: .openGatewayFixRoute)) { _ in
            consumeGatewayFixRoute()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSettingsWindow)) { _ in
            presentRequestedSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: .newConversation)) { _ in
            activateChatsForToolbarAction()
            beginRequestedConversation()
        }
        .onReceive(NotificationCenter.default.publisher(for: .settingsDidChangeRemotely)) { _ in
            Task { await refreshConfiguredBackends() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .coordinatorSettingsDidChange)) { _ in
            Task { await coordinatorNavigation.refresh() }
        }
        .onChange(of: ProSubscriptionStore.shared.hasProAccess) { _, _ in
            Task { await refreshConfiguredBackends() }
        }
        .onChange(of: coordinator.pendingComposerImage != nil) { _, pending in
            guard pending, coordinatorNavigation.isOpen else { return }
            // Staging may upload the original before Send. Never let a
            // hidden direct composer or the next deep link take this image.
            mayOpenCoordinatorOnLaunch = false
            coordinatorScreenshot = coordinator.pendingComposerImage
            coordinator.pendingComposerImage = nil
            activateChatsForToolbarAction()
        }
        .onChange(of: coordinatorNavigation.isOpen) { _, open in
            if !open { coordinatorScreenshot = nil }
        }
    }

    /// An external conversation action (deep-link / New) arrived while Settings
    /// might be showing. Leave the full-window Settings mode so the user lands on
    /// the conversation — but ONLY when no buffered editor is dirty, so the action
    /// can't silently discard unsaved edits. In the dirty case Settings stays up
    /// (the conversation change still applies underneath, visible on Done).
    ///
    /// Marks the close as conversation-driven so the state reaction skips its
    /// deferred-route collection for this one transition — the caller is about to
    /// select the thread the user asked for, and re-opening Settings over it would
    /// answer a newer, explicit request with an older, ambient one. The claim
    /// itself stays out of this function: a second call site is the drift the state
    /// reaction exists to end.
    private func leaveSettingsForConversationAction() {
        guard showingSettings else { return }
        if !settingsVM.editorHasUnsavedChanges {
            settingsClosedForConversationAction = true
            showingSettings = false
            settingsInitialCategory = nil
            settingsInitialFocus = nil
        }
    }

    private func consumeConversationDeepLink(_ note: Notification) {
        leaveSettingsForConversationAction()
        handleDeepLink(note)
    }

    private func presentRequestedSettings() {
        // Clear the deferred-present flag too: it is otherwise consumed only in
        // `onAppear` (the window-was-closed case). The public notification or
        // the Workbench-private relay owns this one-shot category exactly once.
        settingsInitialCategory = coordinator.pendingSettingsCategory
        settingsInitialFocus = coordinator.pendingDiagnosticsFocus
        coordinator.pendingSettingsCategory = nil
        coordinator.pendingDiagnosticsFocus = nil
        coordinator.pendingShowSettings = false
        showingSettings = true
    }

    private func beginRequestedConversation() {
        leaveSettingsForConversationAction()
        startNewConversation()
    }

    // MARK: - Sidebar

    private var coordinatorAction: ((UUID) -> Void)? {
        guard coordinatorNavigation.available else { return nil }
        return { id in openCoordinator(id) }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            // 1. Custom search field — the sidebar's top element. Compose is a
            // toolbar item in this column's own title-bar region
            // (`LeadingToolbarChrome`, attached where `splitView` builds this
            // view), NOT a row here — which is what keeps it reachable once the
            // column collapses and its content unmounts. Carries the 12pt
            // top inset so the column's top rhythm is unchanged. Shared
            // `SidebarSearchField` (same component the iPad sidebar uses); the
            // native `.searchable(placement:.sidebar)` is deliberately unused —
            // it renders in the nav-bar area rather than inline in the column.
            SidebarSearchField(text: $sidebarSearch)
                .padding(.horizontal, 12)
                .padding(.top, 12)

            // 2. Conversation list (toolbar New/Delete suppressed; the window
            // toolbar owns New AND the Delete-All trash — see the `splitView`
            // toolbar block for why ordering forces the trash to column level).
            ConversationListView(
                onSelect: openDirectConversation,
                showsToolbarActions: false,
                externalSearchText: $sidebarSearch,
                customGateways: customGateways,
                configuredRefs: configuredRefs,
                // Persistent window sidebar: highlight the active thread's row.
                selectedConversationID: coordinatorNavigation.isOpen ? nil : selectedConversationID,
                onDeleted: { id in handleConversationDeleted(id) },
                onDeletedAll: { handleAllConversationsDeleted() },
                externalDeleteAllConfirmation: $showDeleteAllConfirmation,
                onConversationsEmptyChanged: { sidebarHasConversations = !$0 },
                selectedCoordinatorID: coordinatorNavigation.selectedID,
                onOpenCoordinator: coordinatorAction,
                allowsOpeningCoordinator: canChangeChatMode
            )
            .disabled(coordinatorNavigation.isLocked)
            .padding(.top, 8)

            Spacer(minLength: 0)

        }
    }

    // MARK: - Gateway picker

    /// Both the toolbar and detail resolve through this window's registry.
    /// The toolbar is a sibling of the detail, so it cannot inherit its environment.
    private var workConversationResolver: WorkDeskConversationResolver {
        WorkDeskConversationResolver(
            resolve: { [coordinator] in coordinator.viewModel(for: $0) },
            reportVisible: { [coordinator, workVisibilityOwnerID] id, visible in
                if visible { coordinator.setWindowVisibleConversation(id, ownerID: workVisibilityOwnerID) }
                else { coordinator.clearWindowVisibleConversation(ifCurrent: id, ownerID: workVisibilityOwnerID) }
            },
            retain: { [coordinator] id, owner in coordinator.retainWorkViewModel(for: id, ownerID: owner) },
            release: { [coordinator] owner in coordinator.releaseWorkViewModel(ownerID: owner) })
    }

    /// Work and Coordinator can both show the same underlying conversation.
    /// A delayed disappearance in one section must not clear the other
    /// section's visible-thread marker, even when the IDs match.
    private var coordinatorConversationResolver: WorkDeskConversationResolver {
        let registry = workConversationResolver
        return WorkDeskConversationResolver(
            resolve: registry.resolve,
            reportVisible: { [coordinator, coordinatorVisibilityOwnerID] id, visible in
                if visible { coordinator.setWindowVisibleConversation(id, ownerID: coordinatorVisibilityOwnerID) }
                else { coordinator.clearWindowVisibleConversation(ifCurrent: id, ownerID: coordinatorVisibilityOwnerID) }
            },
            retain: registry.retain,
            release: registry.release)
    }

    private var gatewayOptions: [GatewayPicker.Option] {
        configuredRefs.map {
            GatewayPicker.Option(ref: $0, name: RemoteAgentRefMetadata.displayName(for: $0, customs: customGateways))
        }
    }

    private var canChangeChatMode: Bool {
        guard chatDestinationIsActive, !showingSettings,
              coordinator.pendingComposerImage == nil else { return false }
        if coordinatorNavigation.isOpen { return !coordinatorNavigation.isLocked }
        guard !windowRecorder.isActivelyRecording, !gatewaySelectionLocked,
              composerDispatching != currentMountIdentity else { return false }
        switch windowRecorder.state {
        case .idle, .error: return true
        case .recording, .processing, .preparingVoice: return false
        }
    }

    /// No need to migrate a direct draft to a different trust boundary.
    /// Its own window lane remains parked until the user returns to it.
    private func openCoordinator(_ id: UUID) {
        guard canChangeChatMode, coordinatorNavigation.available else { return }
        mayOpenCoordinatorOnLaunch = false
        coordinatorNavigation.open(id)
    }

    private func openDirectConversation(_ id: UUID) {
        guard chatDestinationIsActive, !coordinatorNavigation.isLocked else { return }
        mayOpenCoordinatorOnLaunch = false
        if coordinatorNavigation.isOpen { coordinatorNavigation.leave() }
        selectedConversationID = id
    }

    /// Choosing a direct gateway starts a fresh direct chat. An unsent
    /// new-chat draft survives a trip through Coordinator only for the same
    /// recipient. A bound chat is never re-aimed by this control.
    private func chooseDirectGateway(_ ref: RemoteAgentRef) {
        guard canChangeChatMode, configuredRefs.contains(ref) else { return }
        mayOpenCoordinatorOnLaunch = false
        let leavingCoordinator = coordinatorNavigation.isOpen
        if leavingCoordinator {
            coordinatorNavigation.leave()
            if !composerDraft.isEmpty, coordinator.windowViewModel?.boundRef == ref { return }
        }
        if coordinator.windowViewModel != nil || selectedConversationID != nil
            || (leavingCoordinator && selectedRef != ref) {
            resetDirectConversation()
        }
        selectedRef = ref
        userPickedRefForNewChat = true
        coordinator.pendingNewConversationRef = ref
    }

    private var cloneAction: (() -> Void)? {
        guard !coordinatorNavigation.isOpen, let vm = coordinator.windowViewModel,
              vm.canSwitchGateway, vm.hasTurns, vm.boundGatewayAvailable else { return nil }
        return {
            guard canChangeChatMode, !coordinatorNavigation.isOpen,
                  coordinator.windowViewModel === vm else { return }
            mayOpenCoordinatorOnLaunch = false
            vm.showingGatewaySheet = true
        }
    }

    /// Shared gateway chooser; the window keeps its dot outside every
    /// picker/clone/read-only state so the title-bar mark never jumps.
    private var gatewayPickerMenu: some View {
        GatewayPicker(
            options: gatewayOptions,
            selectedRef: selectedRef,
            showsPresence: false,
            onPick: chooseDirectGateway
        )
    }

    /// The ref whose presence the title-bar dot reports: inside a thread the
    /// bound gateway (ONLY while this Mac can still send on it), on the new/empty
    /// state the picker selection (ONLY while it is configured here). Everything
    /// else answers nil — and nil makes the dot DISAPPEAR rather than go red.
    /// A gateway the user has not connected is an offer, not an unfinished task
    /// (`docs/ai-context/spec.md`), so red may only ever mean "configured, and
    /// the probe failed" — never "not set up". A thread bound to a forgotten
    /// gateway shows no dot at all; its recovery banner speaks about it instead.
    ///
    /// TWIN of `ContentView.presenceRef` and `ConversationLibraryView.presenceRef`.
    /// The three must not drift, the same way `refreshConfiguredBackends()` and
    /// `ContentView.refreshGatewayRoster()` must not.
    private var presenceRef: RemoteAgentRef? {
        guard !coordinatorNavigation.isOpen else { return nil }
        if let vm = coordinator.windowViewModel {
            return vm.boundGatewayAvailable ? vm.boundRef : nil
        }
        return configuredRefs.contains(selectedRef) ? selectedRef : nil
    }

    /// Centered principal-toolbar content showing the gateway identity. Always
    /// present once ANY gateway is configured. When Coordinator is set up,
    /// its menu offers both direct chats and Coordinator topics. Moving
    /// existing history to another gateway still requires Clone & continue.
    ///
    /// `hasAnyConfiguredGateway`, never the quick lane's default-scoped flag: the
    /// picker below seeds itself to a gateway that can actually send, so the
    /// stored default not being one of them is no reason to blank the title bar.
    ///
    /// Work supplies its workspace identity in this same slot. The desk sends
    /// nothing to a gateway, so its pill names the collection or project.
    /// The gate is on the CONTENT rather than on the `ToolbarItem` in
    /// `persistentSplitView` — declaring and undeclaring the principal item
    /// re-lays out the bar, and this window's whole arrangement rests on the
    /// toolbar keeping one identity across the section switch.
    ///
    /// WHY the content must never resolve to `EmptyView`: a principal item whose
    /// content is empty produces no `NSToolbarItem` at all, and the pair of
    /// flexible spaces AppKit puts around a principal item is the ONLY thing
    /// holding the `.primaryAction` group — the Chats/Work control — against the
    /// window's trailing edge. Drop the item and that group falls back to the
    /// leading edge of the content region, so the section control jumps to the
    /// left of the divider the moment Work is shown or no gateway is configured.
    /// Work's title and the no-gateway placeholder both keep that item alive.
    ///
    /// The presence dot sits BESIDE the control, not inside its label: only
    /// one of the three controls is a pill it could live inside, so parked
    /// outside it holds the SAME position whichever branch renders, and it
    /// stays its own accessibility element instead of being folded into a
    /// control's label where that control's own label would replace it.
    @ViewBuilder
    private var gatewayToolbarContent: some View {
        if workDestinationIsActive, let personalWorkbenchModel {
            WorkDeskToolbarTitle(workspace: personalWorkbenchModel.workboardViewModel.deskWorkspace)
                .environment(\.workDeskConversationResolver, workConversationResolver)
        } else if coordinatorNavigation.isOpen || coordinatorNavigation.available {
            HStack(spacing: 6) {
                GatewayPresenceDot(ref: presenceRef, diameter: 6)
                CoordinatorGatewayMenu(
                    navigation: coordinatorNavigation,
                    options: gatewayOptions,
                    selectedRef: presenceRef,
                    onOpen: openCoordinator,
                    onDirect: chooseDirectGateway,
                    onClone: cloneAction,
                    directTitle: coordinatorNavigation.isOpen ? nil : coordinator.windowViewModel?.backendDisplayName
                )
                .disabled(!canChangeChatMode)
                .fixedSize()
            }
        } else if !coordinator.hasAnyConfiguredGateway {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
        } else {
            HStack(spacing: 6) {
                GatewayPresenceDot(ref: presenceRef, diameter: 6)
                gatewayControl
            }
        }
    }

    /// The three-way control itself (picker / clone pill / read-only label),
    /// dot-free — see `gatewayToolbarContent` for why the dot is not in here.
    @ViewBuilder
    private var gatewayControl: some View {
        Group {
            if let vm = coordinator.windowViewModel {
                // Clone is now FOLDED into the centered gateway pill: when the
                // thread is clone-eligible (bound, has turns, gateway available,
                // somewhere to switch to) the name pill itself becomes the
                // tappable "Clone & continue" control (chevron-down affordance);
                // otherwise it's a read-only identity label.
                // `hasTurns`, not `!messages.isEmpty` — a freshly minted VM has
                // no messages for a beat after a sidebar switch, which popped
                // the chevron affordance in a frame late.
                if canChangeChatMode, let cloneAction {
                    Button(action: cloneAction) {
                        gatewayPillBackground(
                            HStack(spacing: 4) {
                                Text(vm.backendDisplayName)
                                    .font(.subheadline.weight(.semibold))
                                Image(systemName: "chevron.down")
                                    .font(.caption2)
                            }
                            .foregroundStyle(AppColors.textSecondary)
                        )
                    }
                    // The clone-eligible pill is the one INTERACTIVE thing in the
                    // title bar and looks identical to the read-only label next to
                    // it — so it needs the hover wash to tell them apart. Capsule,
                    // because `gatewayPillBackground` draws one; no
                    // `horizontalPadding`, its 14pt inset is inside that pill.
                    .pointerIconButton(shape: .capsule)
                    .help(String(localized: LocalizedStringResource("conversations.switchGateway", defaultValue: "Clone & continue on another gateway", locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)))
                    .accessibilityIdentifier("toolbar.cloneGateway")
                    .fixedSize()
                } else {
                    gatewayReadOnlyLabel(vm.backendDisplayName)
                }
            } else if configuredRefs.count >= 2 && canChangeChatMode {
                gatewayPickerMenu
                    .fixedSize()
            } else {
                gatewayReadOnlyLabel(
                    RemoteAgentRefMetadata.displayName(for: selectedRef, customs: customGateways)
                )
            }
        }
    }

    /// Shared pill chrome for the title-bar gateway controls (read-only label +
    /// interactive picker) so padding + shape match across both states.
    ///
    /// Sized to the title bar's other controls, not to its own text: 7pt of
    /// vertical inset puts a `.subheadline` line in a ~30pt capsule, which is
    /// the height of the leading New/Sidebar buttons — a name pill several
    /// points shorter than the buttons beside it reads as an accident. 14pt
    /// horizontally, because a capsule needs more side inset than a rounded
    /// rect to look evenly padded at the same optical distance. Both clear
    /// `MacPointer.minTarget` (28), so the hover wash lands ON the pill rather
    /// than spilling past it.
    private func gatewayPillBackground(_ content: some View) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(AppColors.cardBackgroundElevated, in: Capsule())
            .contentShape(Capsule())
    }

    /// Read-only gateway indicator (existing chat / single gateway): the backend
    /// name in a pill, no chevron, no tap — so the title bar natively reads
    /// "info" here vs the interactive picker on a new chat. Dot-free: the
    /// presence dot sits beside every control in `gatewayToolbarContent`.
    private func gatewayReadOnlyLabel(_ name: String) -> some View {
        gatewayPillBackground(
            Text(name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppColors.textSecondary)
        )
        .fixedSize()
    }

    // MARK: - Identity footer

    /// Footer = a single button that opens Settings directly (no menu). The
    /// secondary links (Feedback / Privacy / Terms / About) live in Settings →
    /// About, so the old popup was redundant. Shows the real app icon, not the
    /// line-art menu-bar glyph.
    private var identityFooter: some View {
        SidebarSettingsFooter { showingSettings = true }
            .keyboardShortcut(",", modifiers: .command)
    }

    // MARK: - Sidebar helpers

    /// Start a fresh conversation: clear the WINDOW lane (window returns to the
    /// greeting empty state → picker reappears) and seed the pending backend to
    /// the current picker selection so the next mint binds to it. Window-lane
    /// only — the quick-capture pointer and the popover's quick lane are not
    /// touched by this explicit window action.
    private func startNewConversation() {
        mayOpenCoordinatorOnLaunch = false
        if coordinatorNavigation.isOpen {
            guard !coordinatorNavigation.isLocked else { return }
            coordinatorNavigation.newChat()
            return
        }
        resetDirectConversation()
    }

    /// Also used when a parked direct conversation gets deleted via the
    /// sidebar. Its removal must not create or switch a Coordinator topic.
    private func resetDirectConversation() {
        // Belt-and-braces: setting `selectedConversationID = nil` below fires the
        // onChange cancel+clear only when it was non-nil; do it explicitly so a
        // new-chat→new-chat tap also stops any capture and drops the draft.
        cancelWindowCapture()
        composerDraft = ""
        coordinator.startNewWindowConversation()
        selectedConversationID = nil
        hostMascot = MascotShuffleBag.next()  // fresh shuffle-bag pose for the new empty state
        // Drop the PREVIOUS chat's hand-pick synchronously, before the refresh
        // below can observe it — a genuinely fresh chat starts from the seed
        // ladder (last-used, else the default), not the previous chat's pick.
        userPickedRefForNewChat = false
        coordinator.pendingNewConversationRef = selectedRef
        Task { await refreshConfiguredBackends() }
    }

    /// A conversation was deleted from the sidebar. If it is the thread the
    /// detail pane is showing — via the sidebar selection OR the window lane a
    /// first-turn mint bound WITHOUT touching `selectedConversationID` (see
    /// `currentMountIdentity`) — fall back to the new-chat empty state.
    /// `resetDirectConversation()` is deliberately the entire reaction: it clears
    /// the window lane, the selection, the draft and any in-flight capture
    /// through the same path ⌘N takes, so deletion cannot invent a second
    /// teardown ordering. A mid-turn VM stays alive in the coordinator's
    /// registry until its turn settles; the late reply then hits the store's
    /// not-found verdict, settles its ledger attempt, and is discarded.
    private func handleConversationDeleted(_ id: UUID) {
        guard selectedConversationID == id
            || coordinator.windowViewModel?.conversationID == id else { return }
        resetDirectConversation()
    }

    /// Delete-All destroyed whatever the detail pane was showing; same reset,
    /// guarded so an already-empty new-chat window is not needlessly reshuffled.
    private func handleAllConversationsDeleted() {
        guard selectedConversationID != nil || coordinator.windowViewModel != nil else { return }
        resetDirectConversation()
    }

    /// Take the coordinator's already-resolved new-chat seed, synchronously.
    ///
    /// `selectedRef`'s `@State` initialiser is the compiled-in built-in default,
    /// and on a device whose stored default cannot send that is the one ref a new
    /// chat must never seal to — a conversation binds its gateway at creation and
    /// never re-routes. The detail column mounts on the COORDINATOR's flag, which
    /// can be true before this view's own `refreshConfiguredBackends()` resumes,
    /// so the composer can be live for one actor hop holding whatever `selectedRef`
    /// happens to say. The refresh remains authoritative and overwrites this; this
    /// only ensures the interim value is already a considered one.
    ///
    /// Guarded exactly like the refresh: a hand-pick and a staging lock outrank
    /// the seed, and an existing conversation owns its own bound gateway.
    private func adoptCoordinatorNewChatSeed() {
        guard !gatewaySelectionLocked, !hasParkedDirectDraft,
              !userPickedRefForNewChat,
              coordinator.windowViewModel == nil else { return }
        selectedRef = coordinator.newChatSeedRef
        coordinator.pendingNewConversationRef = selectedRef
    }

    /// Re-read the configured roster and re-seed the new-chat picker selection.
    ///
    /// Every awaited value is gathered BEFORE anything is published, and both the
    /// staging lock and the user's hand-pick are read AFTER the last suspension.
    /// Reading them before it was the bug: `startNewConversation()` fires this
    /// task and returns immediately, so the picker is live while this is still
    /// suspended — the resumed task then overwrote a gateway the user had since
    /// chosen, visibly in the title bar and in the ref the next send seals.
    private func refreshConfiguredBackends() async {
        await coordinatorNavigation.refresh()
        // ONE actor turn for all four values — see the twin in
        // `ContentView.refreshGatewayRoster()`. Do NOT split this into separate
        // awaits or move a read below the guards: each suspension is a window in
        // which a resumed refresh can move the picker under the user, which is the
        // bug the hand-pick flag exists to close.
        let snapshot = await SettingsManager.shared.newChatPickerSnapshot()
        let refs = snapshot.configuredRefs

        // A roster refresh re-seeds the picker, so the ref the title bar is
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
        // observe the OUTGOING pick. Twin of `ContentView.refreshGatewayRoster()`.
        defer {
            if let ref = presenceRef { GatewayPresenceMonitor.shared.observe(ref) }
        }

        configuredRefs = refs
        customGateways = snapshot.badgeRoster
        // ABOVE the guard, deliberately: the default pointer is a property of the
        // DEVICE, not of the chat on screen. Below it this would freeze at whatever
        // it said the last time the window sat on a new chat, so a default that
        // broke while a thread was open would never be mentioned. Same placement
        // argument as the iOS twin.
        defaultGatewayNotice = DefaultGatewayNotice.resolve(
            resolution: snapshot.resolution,
            roster: snapshot.badgeRoster,
            pendingAdoption: snapshot.pendingAdoptionNotice
        )
        guard !gatewaySelectionLocked, !hasParkedDirectDraft else { return }
        // A hand-pick outranks the seed until this chat is minted or the user
        // starts another one. It yields only when the picked gateway is no longer
        // configured at all — and then to the seed ladder, never to another
        // invalid selection.
        if !userPickedRefForNewChat || !refs.contains(selectedRef) {
            selectedRef = NewChatGatewaySeed.resolve(
                configured: refs,
                lastUsed: snapshot.lastUsedRef,
                persistedDefault: snapshot.defaultRef
            )
            userPickedRefForNewChat = false
        }
        // Keep the pending mint-ref in sync with the visible picker label so a
        // first typed turn binds to the gateway the user sees selected. Gated
        // on the WINDOW lane — `pendingNewConversationRef` is window-mint state.
        if coordinator.windowViewModel == nil {
            coordinator.pendingNewConversationRef = selectedRef
        }
    }

    /// A roster sync, even one that removed the original gateway, cannot
    /// redirect the parked draft while the window displays Coordinator.
    private var hasParkedDirectDraft: Bool {
        coordinatorNavigation.isOpen && !composerDraft.isEmpty
    }

    // MARK: - Default-gateway notice

    /// The resolved notice minus anything the user waved off this session.
    private var visibleDefaultGatewayNotice: DefaultGatewayNotice? {
        guard let notice = defaultGatewayNotice else { return nil }
        if let key = notice.dismissalKey, key == dismissedGatewayNoticeKey { return nil }
        return notice
    }

    /// Wave the notice off. The two SESSION states park their identity in
    /// `dismissedGatewayNoticeKey`; `.adopted` has no key because acknowledging the
    /// STORED record is what dismisses it — that acknowledgment survives a relaunch,
    /// and clearing it lets the slot fall through to a broken-default or no-default
    /// notice when the pointer is unhappy again.
    private func dismissDefaultGatewayNotice() {
        guard let notice = defaultGatewayNotice else { return }
        if let key = notice.dismissalKey {
            withAnimation { dismissedGatewayNoticeKey = key }
        } else {
            Task {
                await SettingsManager.shared.acknowledgeDefaultAdoptionNotice()
                await refreshConfiguredBackends()
            }
        }
    }

    /// Land on Settings → Personal AI, which shows BOTH doors: pick a different
    /// gateway, or finish setting up the named one. The full-window mode swap
    /// `unconfiguredEmptyState` and the guided overlay already use.
    ///
    /// One body for three call sites — the banner button, the `.openGatewayFixRoute`
    /// receiver and the `onAppear` arm — so a headless fix request and a click on
    /// the banner cannot land in different places.
    private func openPersonalAISettingsFromNotice() {
        settingsInitialCategory = .personalAI
        showingSettings = true
    }

    /// Land a headless fix request (`GatewayFixRoute.request()`) on
    /// Settings → Personal AI — the `.openGatewayFixRoute` receiver and the
    /// `onAppear` arm, one body, because `consumeIfStillBroken()` is one-shot and
    /// a cold launch never hears the post.
    ///
    /// It re-reads the default first and drops a request whose problem has since
    /// been solved without a pointer write — gateway definitions sync, and a
    /// Keychain that has become readable makes the same pointer sendable.
    /// `ContentView` lands the same request through the same call, so the two
    /// roots cannot disagree about when the route still stands.
    ///
    /// THE GUARD COMES BEFORE THE CLAIM, exactly as on iOS. Settings is already
    /// where this route wanted to send the user, so arriving with it open has
    /// nothing left to do — and forcing a category switch there would tear down
    /// whatever editor is mounted. `consumeIfStillBroken()` is a one-shot
    /// read-and-clear, so claiming first and guarding second would spend the
    /// route and move nothing.
    ///
    /// `settingsJustOpened` is the one exemption, and it is narrow by
    /// construction: only `onAppear`'s deferred-settings block passes it, one
    /// statement after opening Settings itself. Nothing is mounted there, so the
    /// guard is protecting an editor that does not exist, and refusing would drop
    /// an explicit fix request in favour of a deferred category the user asked
    /// for first and less specifically.
    ///
    /// A route left unclaimed here is not lost: both roots re-run the claim once
    /// their Settings surface goes away, so accepting a refusal's offer while
    /// Settings is open still lands the user on Personal AI when they leave. This
    /// root collects it from `.onChange(of: showingSettings)` — the flag itself,
    /// not any single close path, because Done, a reply deep-link and ⌘N all clear
    /// it. iOS collects it from the sheet's own `onDismiss`.
    ///
    /// The one transition that collects nothing is a close a NEWER conversation
    /// action caused (`settingsClosedForConversationAction`). The route is skipped
    /// there rather than spent, so the next ordinary close still lands it.
    private func consumeGatewayFixRoute(settingsJustOpened: Bool = false) {
        Task {
            guard settingsJustOpened || !showingSettings else { return }
            guard await GatewayFixRoute.consumeIfStillBroken() else { return }
            guard settingsJustOpened || !showingSettings else { return }
            openPersonalAISettingsFromNotice()
        }
    }

    // MARK: - Detail column (reused verbatim from ConversationsWindowView)

    // Always drives the SINGLE active VM (selecting binds it). Text + mic in the
    // composer therefore target the same conversation on screen.
    /// Shared mint-on-first-turn send path. Both composer instances (active +
    /// new-chat branch) use the SAME closure so behavior is identical.
    private func sendTypedText(_ dispatch: ComposerTurnDispatch) async -> Bool {
        guard chatDestinationIsActive, !coordinatorNavigation.isOpen else { return false }
        mayOpenCoordinatorOnLaunch = false
        // A project thread that cannot take a new turn refuses here, with the
        // lock notice's own sentence and the draft + staging untouched — the
        // composer stays live so an unsent file survives an archive arriving
        // through sync. A new-chat mint has no project and passes.
        if let target = dispatch.conversationID, let refusal = projectContext.refusal(for: target) {
            coordinator.windowViewModel?.setSendNotice(ProjectActivityRefusalCopy(refusal).sentence)
            return false
        }
        return await coordinator.handleTypedText(dispatch)
    }

    // MARK: - Work project routes

    private func showInWorkAction(for conversationID: UUID) -> (() -> Void)? {
        guard let router = personalWorkbenchModel?.router, router.canShowInWork else { return nil }
        return { router.showConversationInWork(conversationID) }
    }

    private func showWorkForRefusalAction(_ refusal: WorkProjectAccessError, conversationID: UUID) -> (() -> Void)? {
        guard let router = personalWorkbenchModel?.router, router.canShowInWork,
              let project = projectContext.liveProject(for: conversationID) else { return nil }
        return { router.showWorkForRefusal(project.id, refusal) }
    }

    /// Route an STT result from the window mic — the mic-tap path (via the
    /// composer's `onVoiceResult`) AND the duration-cap auto-stop path (via
    /// `windowRecorder.onAutoStopResult`). On success the transcript POPULATES the
    /// shared `composerDraft` for review-then-send (mirrors iOS
    /// `handleTranscriptionResult`). It does not clear the global retry slot: a
    /// concurrent Action-Button capture may own it. On failure the recorder's
    /// own `.error` state drives the composer's banner, so there's nothing to do.
    private func handleWindowVoiceResult(_ result: Result<String, AppError>) async {
        switch result {
        case .success(let text):
            voiceRecovery = nil
            composerDraft = appendingTranscript(text, to: composerDraft)
            AccessibilityAnnouncer.announce(LocalizedStringResource(
                "voice.announce.transcriptAdded",
                defaultValue: "Transcript added"
            , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
        case .failure(let error):
            // Voice hard failure (Workstream A): the missing-model case self-heals
            // upstream in `InAppAudioRecorder`; what remains is a GENUINE hard
            // failure (unsupported language, or a model self-heal that couldn't
            // complete). Keep the composer's inline `.error` banner and add ONE
            // contextual, USER-TAPPED recovery — never an automatic teleport.
            switch error {
            case .appleSpeechModelNotInstalled, .appleSpeechLanguageUnsupported:
                if let cloudID = await SettingsManager.shared.firstConfiguredCloudSTTPresetID() {
                    voiceRecovery = .useCloud(presetID: cloudID)
                } else {
                    voiceRecovery = .openVoiceSettings
                }
            default:
                voiceRecovery = nil
            }
        }
    }

    /// Apply a user-tapped voice recovery: switch to the configured cloud preset,
    /// or open Settings → Voice (user-initiated). Clears the banner + affordance.
    private func applyVoiceRecovery(_ option: VoiceRecoveryOption) {
        windowRecorder.dismissError()
        voiceRecovery = nil
        switch option {
        case .useCloud(let presetID):
            Task { await SettingsManager.shared.setActivePresetID(presetID) }
        case .openVoiceSettings:
            settingsInitialCategory = .voice
            showingSettings = true
        }
    }

    /// Shared contextual voice-recovery button — rendered above BOTH composer
    /// mounts (active + new-chat) so the macOS window matches the iOS hosts.
    @ViewBuilder
    private var voiceRecoveryRow: some View {
        if let option = voiceRecovery {
            VoiceRecoveryButton(option: option) {
                applyVoiceRecovery(option)
            }
            .padding(.horizontal, 16)
            .transition(.opacity)
        }
    }

    /// Stop any in-flight window capture on an explicit context change (thread
    /// switch / New / deep-link / window-close). State-guarded so it's a no-op
    /// when idle. iOS keeps the recorder running across a thread swap (no
    /// cross-thread risk there); the macOS window cancels so a late transcript
    /// can't land in the wrong conversation.
    private func cancelWindowCapture() {
        switch windowRecorder.state {
        case .recording: windowRecorder.cancelRecording()
        case .processing, .preparingVoice: windowRecorder.cancelProcessing()
        case .idle, .error: break
        }
    }

    /// "Type Instead" bridge binding into `coordinator.pendingComposerImage` (the
    /// ⌘⇧2 Screenshot & Ask → typed-composer seam, mirroring `pendingShowSettings`).
    /// Passed to the mounted `MessageComposerBar`, which drains it into staging
    /// for review on appear / on change, then writes nil back through this binding.
    /// The `.openConversationsWindow` post (fired by `typeInsteadFromCapture`)
    /// brings the window forward so the composer is mounted to drain it.
    private var composerImageBridge: Binding<Data?> {
        Binding(
            get: { coordinator.pendingComposerImage },
            set: { coordinator.pendingComposerImage = $0 }
        )
    }

    /// Coordinator takes text only. Screenshot & Ask → Type Instead still
    /// reaches the regular staging pipeline, with an explicit destination.
    /// `presenting` holds the image across the dialog's dismissal.
    private var coordinatorDetail: some View {
        CoordinatorChatView(navigation: coordinatorNavigation, onOpenTask: openDirectConversation)
            .environment(\.workDeskConversationResolver, coordinatorConversationResolver)
            .confirmationDialog(
                Text(LocalizedStringResource(
                    "coordinator.chat.screenshotTitle", defaultValue: "Choose a gateway for your screenshot",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle)),
                isPresented: Binding(
                    get: { coordinatorScreenshot != nil && canChangeChatMode },
                    set: { if !$0 { coordinatorScreenshot = nil } }
                ),
                titleVisibility: .visible,
                presenting: coordinatorScreenshot
            ) { image in
                ForEach(gatewayOptions) { option in
                    Button {
                        guard coordinatorNavigation.isOpen, canChangeChatMode,
                              configuredRefs.contains(option.ref) else { return }
                        chooseDirectGateway(option.ref)
                        coordinator.pendingComposerImage = image
                    } label: { Text(verbatim: option.name) }
                }
                Button(String(localized: "Cancel", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                       role: .cancel) {}
            } message: { _ in
                Text(LocalizedStringResource(
                    "coordinator.chat.screenshotDetail",
                    defaultValue: "This opens a direct chat. If the gateway has a file server, attaching the screenshot uploads a copy.",
                    locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
            }
    }

    @ViewBuilder
    private var detailColumn: some View {
        Group {
            // `hasAnyConfiguredGateway` — the beginner empty state is for a device
            // with NO usable gateway, not for one whose stored default happens not
            // to be usable. `refreshConfiguredBackends()` seeds `selectedRef` from
            // the configured roster, so this column can always send.
            if coordinatorNavigation.isOpen {
                coordinatorDetail
            } else if !coordinator.hasAnyConfiguredGateway {
                // No composer mounts here, so a "Type Instead" screenshot parked on
                // the bridge has nowhere to drain — discard it rather than let it
                // strand and surface in a future unrelated composer. For the same
                // reason this branch gets NO drop target: there is nothing to
                // stage into, and a target here would highlight then refuse.
                unconfiguredEmptyState
                    .onAppear {
                        coordinator.pendingComposerImage = nil
                        cancelDropWork()
                    }
            } else {
                configuredDetail
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Edge-to-edge conversation surface (no floating card). The flat
        // cardBackground reads distinct from the gradient sidebar and runs the
        // full height/width of the detail pane.
        .background(AppColors.cardBackground)
    }

    /// The configured conversation surface — active thread or new chat — and
    /// the drop target that spans it.
    ///
    /// ONE destination wrapping both branches rather than a modifier on each:
    /// two destinations would mean two lifecycles and a `isDropTargeted` that
    /// can be left raised by whichever branch swapped out mid-drag. The frame
    /// expands BEFORE `.onDrop` because a drop destination is exactly the size
    /// of the view it modifies — applying it first would leave the target at
    /// the content's natural size instead of the whole pane.
    @ViewBuilder
    private var configuredDetail: some View {
        // The banner sits INSIDE the drop destination, not above it: this file's
        // header states the drop target spans the whole configured conversation
        // pane, and a strip at the top that silently refused a drop would be
        // exactly the highlight-then-bounce that rule exists to prevent. Capped to
        // the transcript column so it lines up with the conversation it is about.
        VStack(spacing: 0) {
            if let notice = visibleDefaultGatewayNotice {
                DefaultGatewayNoticeBanner(
                    notice: notice,
                    onOpenPersonalAI: { openPersonalAISettingsFromNotice() },
                    onDismiss: { dismissDefaultGatewayNotice() }
                )
                .frame(maxWidth: Constants.Layout.chatContentWidth)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // A project conversation says whose it is, under the bar and above
            // the thread — capped to the transcript column like the banner.
            if let vm = coordinator.windowViewModel,
               let mark = projectContext.liveProject(for: vm.conversationID) {
                ConversationProjectHeaderLine(
                    mark: mark,
                    onShowInWork: showInWorkAction(for: vm.conversationID)
                )
                .transition(.opacity)
            }

            Group {
                if let vm = coordinator.windowViewModel {
                    activeChat(vm: vm)
                } else {
                    newChat
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(dropHighlight)
        .animation(.easeInOut(duration: 0.18), value: isDropTargeted)
        // `.image` covers a web-page image drag, whose provider is a promise
        // with no file URL. `.fileURL` covers everything dragged from Finder,
        // including text and code — those reach the same classifier as the
        // importer. Raw text UTTypes are deliberately NOT advertised: nothing
        // consumes them, so declaring them lights the target for a drag that
        // then bounces, and it makes the pane fight text selection in the
        // transcript.
        .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
            handlePaneDrop(providers)
        }
    }

    /// Full-pane drop affordance. Non-hittable so it never steals the drag it
    /// is describing.
    @ViewBuilder
    private var dropHighlight: some View {
        if isDropTargeted, canAcceptDropNow {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(AppColors.brandAmber, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(AppColors.brandAmber.opacity(0.08))
                    )
                Text(LocalizedStringResource(
                    "composer.drop.prompt",
                    defaultValue: "Drop files to attach"
                , locale: AppLocalization.locale, bundle: AppLocalization.resourceBundle))
                .font(.headline)
                .foregroundStyle(AppColors.brandAmber)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(
                    Capsule().fill(AppColors.cardBackground.opacity(0.92))
                )
            }
            .padding(8)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    // MARK: - Pane drop handling

    /// The mount a drop landing right now belongs to. Derived from
    /// `windowViewModel` — the same state `configuredDetail` branches on — and
    /// NOT from `selectedConversationID`, which a first-turn mint deliberately
    /// leaves untouched.
    private var currentMountIdentity: ComposerMountIdentity {
        coordinator.windowViewModel.map { .conversation($0.conversationID) } ?? .newChat
    }

    /// Accept a drop and start every load synchronously.
    ///
    /// Returning true only ACCEPTS the drag; it promises nothing about later
    /// resolvability, which is why each load is started here and never inside a
    /// `Task` (that might not begin until after this returns).
    private func handlePaneDrop(_ providers: [NSItemProvider]) -> Bool {
        guard canAcceptDropNow else { return false }

        let routed = providers.compactMap { provider -> (NSItemProvider, DropProviderRoute)? in
            let route = ComposerDropRouting.route(
                hasFileURL: provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                canLoadImage: provider.canLoadObject(ofClass: NSImage.self)
            )
            return route == .unsupported ? nil : (provider, route)
        }
        guard !routed.isEmpty else { return false }

        let session = DropSession<ResolvedDropItem>(
            destination: currentMountIdentity,
            count: routed.count
        )
        dropSession = session
        for (index, entry) in routed.enumerated() {
            startDropLoad(entry.0, route: entry.1, index: index, session: session)
        }
        return true
    }

    /// Start ONE provider's load and arm its watchdog.
    private func startDropLoad(_ provider: NSItemProvider,
                               route: DropProviderRoute,
                               index: Int,
                               session: DropSession<ResolvedDropItem>) {
        let typeIdentifier = route == .fileURL
            ? UTType.fileURL.identifier
            : UTType.image.identifier

        let progress = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
            // The copy is done OFF the main actor: a dropped file can live on a
            // network or not-yet-downloaded iCloud volume, where copying blocks.
            let resolved: ResolvedDropItem = {
                guard let data else { return .failed }
                switch route {
                case .imageData:
                    return .image(data)
                case .fileURL:
                    guard let url = URL(dataRepresentation: data, relativeTo: nil) else { return .failed }
                    // FOLDERS are rejected BEFORE the copy — `copyItem` recurses,
                    // so the downstream guard in `stageOneFile` would only run
                    // after the whole tree had already been duplicated into temp.
                    guard !ComposerDropRouting.isDirectory(url),
                          let staged = AttachmentStagingFile.copyUnderScope(url) else { return .failed }
                    // The staging leaf is prefixed, so the name the user knows
                    // travels separately from here on.
                    return .file(DroppedFileSource(
                        url: staged,
                        originalName: url.lastPathComponent,
                        isAppOwned: true
                    ))
                case .unsupported:
                    return .failed
                }
            }()
            Task { @MainActor in
                finishDropSlot(index, with: resolved, session: session)
            }
        }
        dropLoadProgresses.append(progress)

        // A provider that never calls back would otherwise hold the batch — and
        // the Send gate — open forever. Fail just that slot and let the rest
        // through.
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Constants.dropProviderLoadTimeoutSeconds))
            guard !Task.isCancelled, !session.isFinished else { return }
            progress.cancel()
            finishDropSlot(index, with: .failed, session: session)
        }
        dropTimeoutTasks.append(watchdog)
    }

    /// Record one slot's outcome and hand the batch over once every slot is in.
    @MainActor
    private func finishDropSlot(_ index: Int,
                                with item: ResolvedDropItem,
                                session: DropSession<ResolvedDropItem>) {
        // A result for a session that is no longer ours (navigation cancelled
        // it, or it already completed) owns a temp nothing else knows about.
        guard dropSession === session else {
            reclaim(item)
            return
        }
        if case .rejected(let orphan) = session.resolve(index: index, with: item),
           let orphan {
            try? FileManager.default.removeItem(at: orphan.url)
        }
        guard let batch = session.takeBatch() else { return }
        clearDropLoadBookkeeping()
        dropSession = nil
        pendingDropBatch = batch
    }

    private func reclaim(_ item: ResolvedDropItem) {
        guard case .file(let source) = item, source.isAppOwned else { return }
        try? FileManager.default.removeItem(at: source.url)
    }

    private func clearDropLoadBookkeeping() {
        for task in dropTimeoutTasks { task.cancel() }
        dropTimeoutTasks.removeAll()
        dropLoadProgresses.removeAll()
    }

    /// Abandon all drop work and reclaim every file the window still owns.
    ///
    /// Called when the destination stops existing — a conversation switch, the
    /// Settings mode swap, an unconfigured gateway, window teardown. A batch is
    /// DISCARDED rather than redirected: a file dropped on one conversation
    /// must never surface in another.
    private func cancelDropWork() {
        // Cancel BEFORE clearing — the bookkeeping sweep empties this list.
        for progress in dropLoadProgresses { progress.cancel() }
        clearDropLoadBookkeeping()
        if let session = dropSession {
            for source in session.cancel() {
                try? FileManager.default.removeItem(at: source.url)
            }
        }
        dropSession = nil
        if let parked = pendingDropBatch {
            for source in parked.appOwnedSources {
                try? FileManager.default.removeItem(at: source.url)
            }
        }
        pendingDropBatch = nil
        isDropTargeted = false
    }

    /// ACTIVE thread: messages fill, composer pinned to the bottom.
    private func activeChat(vm: ConversationDetailViewModel) -> some View {
        VStack(spacing: 0) {
            // Thread fills the pane width (scrollbar at the window edge); its
            // message column is capped + centered internally via contentMaxWidth.
            ConversationThreadView(
                viewModel: vm, settingsVM: settingsVM, contentMaxWidth: Constants.Layout.chatContentWidth,
                emptyMascot: hostMascot,
                allowsNewAttempts: projectContext.allowsNewTurns(for: vm.conversationID)
            )
                // INSIDE the `.id` boundary so a sidebar switch tears the
                // reporter down/re-mounts it with the thread (clean
                // appear/disappear per conversation, no onChange plumbing).
                .modifier(WindowThreadVisibilityReporter(
                    coordinator: coordinator,
                    conversationID: vm.conversationID
                ))
                .id(vm.conversationID)
                .frame(maxHeight: .infinity)
            // Contextual voice hard-failure recovery — above the composer (whose
            // inline `.error` banner names the failure). One user-tapped button.
            voiceRecoveryRow
                .frame(maxWidth: Constants.Layout.chatContentWidth)
                .frame(maxWidth: .infinity)
            // A project thread that cannot take a new turn says so ABOVE the
            // composer, which stays mounted: its staged attachments are view
            // state and would be torn down by a swap. `sendTypedText` refuses
            // with the same sentence, so the draft and the staging survive.
            if let refusal = projectContext.refusal(for: vm.conversationID) {
                ProjectActivityLockNotice(
                    refusal: refusal,
                    onShowInWork: showWorkForRefusalAction(refusal, conversationID: vm.conversationID)
                )
                .frame(maxWidth: Constants.Layout.chatContentWidth)
                .frame(maxWidth: .infinity)
                .transition(.opacity)
            }
            // Composer sits on the same readable column as the thread, centered.
            MessageComposerBar(
                viewModel: vm,
                onSendText: sendTypedText,
                recorder: windowRecorder,
                draft: $composerDraft,
                onVoiceResult: handleWindowVoiceResult,
                settingsVM: settingsVM,
                selectedRef: selectedRef,
                newChatGatewaySelectionLocked: $newChatGatewaySelectionLocked,
                pendingStagedImage: composerImageBridge,
                mountIdentity: .conversation(vm.conversationID),
                pendingDropBatch: $pendingDropBatch,
                dispatchingIdentity: $composerDispatching,
                isDropResolving: isDropResolving,
                resolvingDropCount: resolvingDropCount,
                onComposerEngaged: {
                    // Resolve the ref WHEN IT RUNS, never captured: this mount
                    // is keyed per conversation, but the window's bound gateway
                    // can still change under it (a clone landing, a forget), and
                    // a captured ref would re-check the wrong machine.
                    guard let ref = presenceRef else { return }
                    GatewayPresenceMonitor.shared.observe(ref)
                }
            )
            // Attachment staging is view-local @State. Give each active
            // conversation its own mount so A → B runs A's onDisappear/deferred
            // teardown instead of carrying A's tiles into B.
            .id(ComposerMountIdentity.conversation(vm.conversationID))
            // The cap wraps the WHOLE bar, so the bar's own 16/12 inset is spent
            // inside the column and the card lands one bar-inset narrower than it.
            // Work's pinned bar reproduces this chain position exactly.
            .composerReadableWidth()
        }
    }

    /// NEW CHAT: gateway capsule on top (new-chat only), mascot + composer
    /// centered as one group (no big void) via the bracketing `Spacer`s.
    @ViewBuilder
    private var newChat: some View {
        // GeometryReader at this level reads the ACTUAL available window height
        // (not a fixed inner frame), so the mascot can shrink when the window is
        // short. The proxy is read here and the resolved height passed down — a
        // GeometryReader inside `newChatEmptyState` would only ever see its own
        // fixed frame, making the compact branch dead code.
        GeometryReader { proxy in
            let mascotHeight: CGFloat = proxy.size.height < 360 ? 120 : 160
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                VStack(spacing: 20) {
                    newChatEmptyState(mascotHeight: mascotHeight)
                    VStack(spacing: 8) {
                        voiceRecoveryRow
                        MessageComposerBar(
                            viewModel: nil,
                            onSendText: sendTypedText,
                            recorder: windowRecorder,
                            draft: $composerDraft,
                            onVoiceResult: handleWindowVoiceResult,
                            settingsVM: settingsVM,
                            selectedRef: selectedRef,
                            newChatGatewaySelectionLocked: $newChatGatewaySelectionLocked,
                            pendingStagedImage: composerImageBridge,
                            mountIdentity: .newChat,
                            pendingDropBatch: $pendingDropBatch,
                            dispatchingIdentity: $composerDispatching,
                            isDropResolving: isDropResolving,
                            resolvingDropCount: resolvingDropCount,
                            onComposerEngaged: {
                                // The new-chat mount: `presenceRef` follows the
                                // picker here, so typing re-checks whichever
                                // gateway the next turn would bind to.
                                guard let ref = presenceRef else { return }
                                GatewayPresenceMonitor.shared.observe(ref)
                            }
                        )
                        // Keep the VM-less minting composer explicitly distinct
                        // from every established-conversation mount.
                        .id(ComposerMountIdentity.newChat)
                    }
                }
                .frame(maxWidth: Constants.Layout.chatContentWidth)
                .frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Selection sync (copied verbatim)

    private func onAppear() {
        // Route a duration-cap auto-stop (300 s) through the SAME success handler
        // as a mic-tap stop — a capped recording must POPULATE the field, not
        // vanish (Part 1e parity with iOS). Idempotent re-assignment is safe.
        windowRecorder.onAutoStopResult = { result in
            Task { await handleWindowVoiceResult(result) }
        }
        // Off-screen drift guard: re-center if the restored frame isn't inside
        // any visible screen.
        recenterIfOffscreen()

        // Open on the live thread: prefer the window's own lane (reopen lands
        // where the user left off), else fall back to the QUICK lane — first
        // open shows the hotkey conversation (continuity from popover to
        // window), and it also covers the "Open window…" hand-off race where
        // the deep-link bound the window lane before this view existed.
        // A notification can bind the window lane before SwiftUI mounts.
        // Preserve that explicit target. The passive fallback to a quick
        // conversation below does not outrank a launch preference.
        if selectedConversationID != nil || coordinator.windowViewModel != nil
            || coordinator.pendingComposerImage != nil {
            mayOpenCoordinatorOnLaunch = false
        }
        if selectedConversationID == nil {
            selectedConversationID = coordinator.windowViewModel?.conversationID
                ?? coordinator.quickViewModel?.conversationID
        }
        if let id = selectedConversationID { coordinator.openConversation(id) }
        // Deferred settings present (menu-bar "Settings…" opened the window).
        var settingsJustOpened = false
        if coordinator.pendingShowSettings {
            settingsInitialCategory = coordinator.pendingSettingsCategory
            settingsInitialFocus = coordinator.pendingDiagnosticsFocus
            coordinator.pendingSettingsCategory = nil
            coordinator.pendingDiagnosticsFocus = nil
            coordinator.pendingShowSettings = false
            showingSettings = true
            settingsJustOpened = true
        }
        // AFTER the deferred-settings block on purpose: an explicit fix request is
        // the more specific ask, so it must land on Personal AI even when a stale
        // deferred category pointed somewhere else. Paired with the `.onReceive`
        // above because the claim is one-shot and a cold launch — or a window
        // opened by the route itself — never hears the post.
        //
        // `settingsJustOpened` is what makes that first sentence TRUE rather than
        // merely intended. The claim runs in a `Task`, so it reads `showingSettings`
        // after this function returns and would find the flag the block above just
        // set — and the presentation guard would drop the route on the floor. The
        // guard exists to protect a MOUNTED editor from being torn down, and
        // Settings opened one statement ago with nothing in it.
        consumeGatewayFixRoute(settingsJustOpened: settingsJustOpened)
        adoptCoordinatorNewChatSeed()
        // Seed the gateway-picker list + selection.
        Task {
            await refreshConfiguredBackends()
            guard mayOpenCoordinatorOnLaunch else { return }
            if await SettingsManager.shared.coordinatorStartsHere() {
                await ProSubscriptionStore.shared.awaitInitialAccess(maximumWait: .seconds(3))
                await coordinatorNavigation.refresh()
            }
            guard mayOpenCoordinatorOnLaunch else { return }
            mayOpenCoordinatorOnLaunch = false
            guard coordinatorNavigation.startsHere,
                  composerDraft.isEmpty, !userPickedRefForNewChat else { return }
            openCoordinator(ConversationRecord.coordinatorHomeID)
        }
        // Warm the Apple on-device model state so the pre-mic gate has a
        // ready cache (no hot-path latency). Cheap no-op for a cloud STT; the
        // gate re-checks the active provider itself before presenting anything.
        Task { await settingsVM.checkAppleModelStatus() }
    }

    private func handleDeepLink(_ note: Notification) {
        guard let idString = note.userInfo?[NotificationDeepLink.conversationIDKey] as? String,
              let id = UUID(uuidString: idString) else { return }
        mayOpenCoordinatorOnLaunch = false
        if coordinatorNavigation.isOpen { coordinatorNavigation.leave() }
        coordinator.openConversation(id)
        selectedConversationID = id
    }

    /// If the key window's frame doesn't intersect any screen's visible frame
    /// (e.g. a disconnected external display), re-center it on the main screen.
    private func recenterIfOffscreen() {
        DispatchQueue.main.async {
            guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) else { return }
            let frame = window.frame
            let onScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
            if !onScreen { window.center() }
        }
    }

    // MARK: - Empty states

    private var unconfiguredEmptyState: some View {
        UnconfiguredEmptyState(mascot: hostMascot, mascotHeight: 140, action: openGuidedSetupFromEmptyState)
    }

    /// The one door from an unconfigured empty state — Chats' and Work's —
    /// into guided setup. Deep-links straight into it, opening Settings on
    /// Personal AI too (so the primer's "Set up manually" has the list to land
    /// on), then presents the overlay — this view owns `guidedHost`, no latch.
    private func openGuidedSetupFromEmptyState() {
        settingsInitialCategory = .personalAI
        showingSettings = true
        guidedHost.present()
    }

    /// New-chat empty state — mirrors the iOS `ConversationThreadView.emptyThreadHint`
    /// (mascot + the same "Type a message or tap the mic." hint). Shown when the
    /// composer is mounted but no conversation is active yet.
    private func newChatEmptyState(mascotHeight: CGFloat) -> some View {
        VStack(spacing: 16) {
            EmptyStateMascot(pose: hostMascot, height: mascotHeight)
            Text("Type a message or tap the mic.")  // xcstrings: composer
                .font(.callout)
                .foregroundStyle(AppColors.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Feeds `MenuBarCoordinator.windowVisibleConversationID` — the "user is
/// looking at this thread in the main window" pin that suppresses AND clears
/// the menu-bar dots (yellow unread / red failure) for the visible thread.
/// Both `\.appearsActive` and the selected Workbench destination gate every
/// report: a thread mounted behind Work or in a backgrounded/miniaturized window
/// reports nothing, so a reply landing there still raises the dot. Becoming the
/// visible Chat again re-reports and clears any cue the person can now see.
private struct WindowThreadVisibilityReporter: ViewModifier {
    let coordinator: MenuBarCoordinator
    let conversationID: UUID
    @State private var visibilityOwnerID = UUID()
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.workbenchDestinationIsActive) private var workbenchDestinationIsActive

    private var isVisible: Bool {
        appearsActive && workbenchDestinationIsActive
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                // Inactive at mount → no-op (never report nil here: the OLD
                // thread's guarded `.onDisappear` clear owns that hand-off).
                updateVisibility(isVisible)
            }
            .onChange(of: appearsActive) { _, _ in
                updateVisibility(isVisible)
            }
            .onChange(of: workbenchDestinationIsActive) { _, _ in
                updateVisibility(isVisible)
            }
            .onDisappear {
                coordinator.clearWindowVisibleConversation(ifCurrent: conversationID, ownerID: visibilityOwnerID)
            }
    }

    private func updateVisibility(_ visible: Bool) {
        if visible {
            coordinator.setWindowVisibleConversation(conversationID, ownerID: visibilityOwnerID)
        } else {
            coordinator.clearWindowVisibleConversation(ifCurrent: conversationID, ownerID: visibilityOwnerID)
        }
    }
}

#endif
