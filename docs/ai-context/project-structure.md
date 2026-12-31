# Conduck — Repository Structure

*This file changes only when a folder is added or removed, or when the Xcode target topology changes. It is a map, not an inventory: it never lists individual files, because the filesystem already does that better and never goes stale.*

If you want to know what a particular file does, open it. Every source file carries a header comment explaining its job and, where the design is not obvious, why it works the way it does — `CONTRIBUTING.md` requires it. This document exists to tell you *which* file to open.

---

## Top of the repository

| Path | What it is |
|---|---|
| `README.md` | What Conduck connects to and how to build it. Read this first. |
| `CONTRIBUTING.md` | Glossary, building under your own Apple identity, coding conventions and DCO sign-off. |
| `SECURITY.md` | How to report a vulnerability privately. |
| `LICENSE` · `NOTICE` · `THIRD_PARTY_NOTICES.md` | Apache-2.0 and the licences of bundled dependencies. |
| `TRADEMARKS.md` | The brand carve-out: the name and the duck artwork are not covered by the code licence. |
| `docs/ai-context/` | This file and `spec.md`, the architecture document. Written to be read by both people and AI coding agents. |
| `docs/qa/` | The in-app QA harness and the manual test scenarios that go with it. |
| `branding/` | Neutral placeholder artwork for community builds, and a README explaining how it is regenerated. |
| `scripts/` | The checks CI runs, plus a few maintenance tools. `spec.md` says which rules are upheld by one of these rather than by review. |
| `.github/workflows/` | Continuous integration. A cheap Linux job runs the source guards — the `scripts/` checks that keep this repository's own rules true, including the one that enforces this document — and the simulator test suites are gated on it, so a one-line violation is never discovered by an expensive macOS matrix. |
| `.githooks/` | Optional local hooks. Enable with `git config core.hooksPath .githooks`. |
| `Conduck/` | The Xcode project and all Swift source. Everything below is inside it. |

---

## The Xcode project

| Path | What it is |
|---|---|
| `Conduck/Conduck.xcodeproj/` | The project file, the schemes, and the pinned versions of the three Swift package dependencies. |
| `Conduck/Configs/` | `Identity.xcconfig` — every identity-bearing value as a build variable rather than a hardcoded string: bundle identifiers, App Group and iCloud container, display name, version numbers, the entitlements variant, the App Store identifier and the sign-in callback scheme. The Keychain group is not set here; the entitlements derive it from the bundle-identifier base. Ships with community defaults; a private, gitignored override file alongside it substitutes another identity without touching source. |

---

## The main app — `Conduck/Conduck/`

One target covers iPhone, iPad and Mac. The Mac build is a full Dock application *and* a menu-bar agent; both live here. The target's platform settings, and the iOS share extension's device families, also list visionOS, which nothing else in the repository acts on: no source file branches on it, no scheme or workflow names a visionOS destination, and no continuous-integration job builds one. Read the supported set as the three platforms above until that setting is either removed or backed by a build.

| Folder | What lives there |
|---|---|
| *(top level)* | The app entry point and the top-level window and scene wiring shared by all three platforms. |
| `Models/` | Conversation and message records, preferences, errors, request and reply formats, usage aggregation and the versioned Core Data model. The Watch also compiles many of these types. Keep shipped model versions intact because each is a possible starting point for an upgrade. |
| `Models/Diagnostics/` | The data behind the in-app diagnostics screen, including the plain-English explanations shown for each check. |
| `Services/` | Recording, conversation and usage persistence, settings, capture and retry queues, content sync, image and text extraction, permissions, device identity and phone-side Watch transport. |
| `Services/KeyArrival/` | iCloud Keychain delivers a synced secret opportunistically and posts no arrival event, so a device still waiting on one has nothing to converge on and stays quietly degraded. This holds the shared, bounded, foreground-only poller that each waiting subject takes its own instance of, instead of a hand-rolled wait per subject — the bounds are settled in one place rather than in every place that can be waiting. |
| `Services/RemoteAgent/` | Everything that talks to the user's AI. One network client serves every gateway kind; what differs between kinds is a capability descriptor, not a code path. Also holds pairing-payload import and export, certificate-trust evaluation, background upload and download, and the file-server client. |
| `Services/STT/` | Speech to text: the provider protocol, the shared request-building and response-decoding machinery, connection testing, and the on-device Apple engine. |
| `Services/STT/Providers/` | A file here only when a vendor cannot use the shared request and decode machinery — a bespoke probe or body factory for the ones that deviate. Vendors that fit the standard shape have no file at all. Adding a vendor means registering it in `Services/STT/STTProvider.swift` and the metadata lists beside it; a file here is the exception, not the step. |
| `Services/TTS/` | Sentence segmentation, read-aloud queues, playback, audio session handling and coordination between speakers. The Watch has its own engine behind the same protocol. |
| `Services/Storage/` | Storage interfaces and live/test adapters for App Group defaults, iCloud settings, Keychain and durable content-sync preferences. `scripts/check-storage-seam.sh` guards access to the underlying platform stores. |
| `ViewModels/` | View state for chats, Coordinator tasks and routing, usage, settings, diagnostics and pairing import. |
| `Views/` | SwiftUI, split by area below. |
| `Views/Conversation/` | Direct chats, the Coordinator timeline and destination review, the composer and attachment handling. |
| `Views/Settings/` | The largest folder in the app. Every settings screen for every platform, plus the guided gateway-setup flow. iPhone/iPad and Mac have deliberately separate screen hierarchies here rather than one adaptive layout. Coordinator settings and the usage dashboard live here too. |
| `Views/Onboarding/` | The first-run flow, including the choice between a self-hosted gateway and a hosted model. |
| `Views/Components/` | Shared controls and helpers for attachment previews, share sheet presentation and keyboard dismissal. |
| `Intents/` | Voice input for direct chat, Coordinator requests, network readiness and shortcut registration. |
| `MenuBar/` | The Mac menu bar, its popover, global shortcuts and the registry that lets windows and the popover share live conversations. |
| `ScreenCapture/` | Mac region selection for Screenshot & Ask. |
| `CarPlay/` | Hands-free conversations and gateway selection. The car has its own recorder, audio session handling and end-of-speech detection because its interruption rules differ from the phone's. |
| `QA/` | The QA harness — debug flags, an accessibility hierarchy dump, an on-screen banner, screenshot seeding. Every file here compiles out of Release builds behind its own `#if DEBUG`; the folder has no special target membership. |
| `Utilities/` | Cross-cutting helpers, and `Constants.swift`, which owns the app's tunable limits, its storage keys and its identity namespace. When a document needs to refer to a number, it names the constant here rather than writing the number down. |
| `Resources/` | The bundled Shortcut, the voice-activity-detection model, speech-probe fixtures, and legal text. |
| `Assets.xcassets` | Icons and colours. Community builds carry the placeholder art from `branding/`. |

---

## The other targets

| Path | What it is |
|---|---|
| `Conduck/ConduckShareExtension/` | The iOS share sheet offers gateways and recent chats. It records the selected destination in a manifest for the main app to read from the App Group inbox, so a change of default cannot redirect a pending share. |
| `Conduck/ConduckShareExtensionMac/` | Mac sharing uses the same inbox. The view, controller, target filter and web page capture adapt to the platform. Tests keep the target snapshot and manifest identical across both extensions and the app. |
| `Conduck/ConduckWatch Watch App/` | The watchOS app. It reuses the phone's models and service layer (see the shared-source rules below) but none of its views. |
| `Conduck/ConduckWatch Watch App/Services/` | The Watch recorder, audio session, network client, relay and pending queue, file descriptions from the phone, deep link routing and logging with hostname redaction. |
| `Conduck/ConduckWatch Watch App/Views/` | The Watch conversation list, thread, composer and welcome screens. |
| `Conduck/ConduckWatch Watch App/Models/` | The Watch conversation view model and its request type. |
| `Conduck/ConduckWatch Watch App/QA/` | Seeding for App Store screenshot capture. |
| `Conduck/ConduckWatch/` | The Watch widget extension — the control that appears in Control Center, the Smart Stack and on the Action Button. It is a separate binary, so it carries its own copy of the recording coordinator and its own variant of the capture intent. |
| `Conduck/ConduckTests/` | The main test suite. Includes several named drift-guard and contract tests, each naming in its own header the rule it protects; `spec.md` says why those rules are held by a test rather than by review. |
| `Conduck/ConduckTests/RemoteAgent/` | Gateway tests, including the converse wire-contract test. The named drift guards live one level up, in `Conduck/ConduckTests/` itself. |
| `Conduck/ConduckTests/Providers/` | Per-vendor speech provider tests. |
| `Conduck/ConduckTests/Fixtures/` · `Conduck/ConduckTests/Resources/` | Test data with no Swift in it — a captured gateway reply and DER-encoded certificates the trust-evaluation tests parse. `scripts/check-folder-map.sh` finds folders by the Swift source inside them, so it structurally cannot notice a resource-only folder. These two are mapped only because this row exists; delete it and nothing will ever report them missing. |
| `Conduck/ConduckWatchTests/` | Watch-only logic that the main suite cannot see, hosted by the Watch app. **See the footgun below before adding a file here.** |

---

## How source reaches a target

Seven targets: the app, two share extensions, the Watch app, the Watch widget extension, and two test bundles.

Six of the seven use **filesystem-synchronized groups** — Xcode compiles whatever is on disk in that folder, so a new Swift file joins its target automatically and the project file does not change. This is why adding a file almost never produces a merge conflict here.

Three consequences worth knowing:

**The project file lists the app sources that also compile for the Watch.** These include models, storage, the gateway client, Coordinator voice routing, speech recognition and read-aloud services. The Watch target includes only the files on that list.

That has a footgun in the opposite direction to the one you would guess. **A new file under `Conduck/Conduck/` does *not* reach the Watch.** If Watch code needs it, you have to add it to that list in the project file — which is the one case where adding a file does edit the project file, and therefore the one case that can produce a merge conflict. Conversely, a file the Watch never sees needs no platform gating at all: it is free to use frameworks watchOS lacks.

Where a file *is* shared but only partly applies, the gating happens inside it with `#if !os(watchOS)`, which is why a handful of shared files compile to almost nothing on the wrist.

**The Watch has its own copy of anything it cannot share.** Where a type genuinely cannot be common — the Watch-side half of the phone relay is the main case — the two sides hold literal duplicates of the same wire constants, because neither target can see the other's symbols. A one-character rename on one side breaks the relay at runtime with no compile error, which is why a drift-guard test compares the two files' text directly.

**`ConduckWatchTests` is the one target with no synchronized group at all**, so every test file in it is referenced explicitly in the project file. (It is not the only place explicit references appear — the main app also compiles two files from the macOS share extension's folder that way, so its helpers can be unit-tested.) **A new file dropped into that folder will not compile and its tests will not run — silently.** You have to add it to the target in Xcode. Nothing warns you, which is exactly what makes it dangerous: the suite still passes, having quietly skipped your test.

Three build configurations exist: `Debug`, `Release`, and `Debug-Testing`. All three read their identity variables from `Conduck/Configs/Identity.xcconfig`.

Several things in the project file fail silently if you touch them. The macOS share extension's embed step and its target dependency must both carry the platform filter as a **plural array** — Xcode ignores the singular macOS token, and the macOS extension then embeds into the iOS build. No identity-bearing value may be written directly into a build setting: those come from the xcconfig, and hardcoding one defeats the community/official split without breaking anything visibly.

The same split also runs through the app's entitlements, which are four files rather than one — `Conduck/Conduck/Conduck-Community.entitlements` and `Conduck/Conduck/Conduck-Official.entitlements` for iOS, selected by a build variable, and a `-macOS` twin of each that the macOS product signs instead (a per-SDK build setting), because macOS names the push entitlement under a different key and drops the iOS one. Xcode's capability editor writes only to whichever variant the active configuration selects and never touches the others, so a capability added through the capabilities UI lands in one build and is silently missing from the rest. Edit all four files by hand, and check the variants you are not building.

---

## Where to start

| If you are changing… | Start in |
|---|---|
| How a turn reaches the user's AI, or adding a gateway kind | `Conduck/Conduck/Services/RemoteAgent/` |
| Speech recognition, or adding a speech vendor | `Conduck/Conduck/Services/STT/` |
| Spoken replies | `Conduck/Conduck/Services/TTS/` |
| Conversation storage and content sync | `Conduck/Conduck/Services/` and `Conduck/Conduck/Services/Storage/` |
| Usage measurement — what is recorded, or how it is shown | `Conduck/Conduck/Services/` for the writes; `Conduck/Conduck/Models/` for the aggregation; `Conduck/Conduck/ViewModels/` and `Conduck/Conduck/Views/Settings/` for the dashboard |
| The conversation database schema | `Conduck/Conduck/Models/Conversations.xcdatamodeld` — add a version for schema changes. The CloudKit schema is additive. Each platform opens the `Core` configuration. The model retains the separate `Blobs` configuration for compatibility, but no app target mounts that store. |
| Anything persisted, synced, or kept secret | `Conduck/Conduck/Services/Storage/` — go through the seam |
| The message thread or the composer | `Conduck/Conduck/Views/Conversation/` |
| Coordinator routing and task history | `Conduck/Conduck/Services/RemoteAgent/` and `Conduck/Conduck/ViewModels/` |
| A settings screen | `Conduck/Conduck/Views/Settings/` — check whether the Mac hierarchy needs the same change |
| Watch behaviour | `Conduck/ConduckWatch Watch App/` |
| CarPlay behaviour | `Conduck/Conduck/CarPlay/` |
| Share-sheet behaviour | Both extension folders, and the inbox drainer in `Conduck/Conduck/Services/` |
| Voice capture | `Conduck/Conduck/Services/AudioRecorder.swift`, with `InAppAudioRecorder.swift` beside it wrapping the in-app thread flow — then check the surfaces you are *not* changing. `Conduck/Conduck/CarPlay/`, `Conduck/ConduckWatch Watch App/Services/` and `Conduck/ConduckWatch/` each own a separate recorder on purpose, so none of them inherits a fix made here |
| A user-visible string | `Conduck/Conduck/Localizable.xcstrings`, and `Conduck/ConduckWatch Watch App/Localizable.xcstrings` if the wrist shows it too; each share extension carries a catalogue of its own as well. They are independent catalogues, so a string more than one target displays is written in each — including a string that lives in a file the Watch compiles from the app target, because the lookup still resolves against the Watch's own bundle |
| A tunable limit | `Conduck/Conduck/Utilities/Constants.swift` |

Before changing a subsystem, read the corresponding part of [`spec.md`](spec.md) — it records decisions that the code cannot tell you, including several designs that were deliberately rejected.
