// SPDX-License-Identifier: Apache-2.0

// Conduck
// InAppAudioRecorder.swift
//
// The composer owns one microphone session and one cancellable transcription.
// A manual stop and the duration limit share the same transcription task.
// Only a recoverable failure in a direct chat can put audio in the retry queue.
// Coordinator has no selected recipient yet, so its drafts must stay separate.

import Foundation
import AVFoundation
import Observation
import Speech
import os.log

/// State of an in-app mic capture session. View models drive UI off this.
enum InAppAudioRecorderState: Equatable {
    case idle
    /// `startedAt` is the capture's start instant — a STABLE value set ONCE,
    /// NOT a ticking elapsed. The `mm:ss` display derives elapsed from it inside
    /// a leaf `TimelineView` (`LiveRecordingStatusIndicator`), so `state` no
    /// longer mutates 10×/sec. The old `.recording(elapsed:)` re-published every
    /// 0.1s, which re-evaluated the whole composer (a sibling of the heavy chat
    /// `ScrollView`) and drove the macOS layout-recursion freeze.
    case recording(startedAt: Date)
    case processing
    /// Self-heal in place: the active Apple on-device model isn't installed, so
    /// the composer is downloading it before transcribing the SAME recording.
    /// `nil` = indeterminate (request spin-up, before any progress reports);
    /// `0…1` once the AssetInventory download reports a fraction. NOT a re-record
    /// — the compressed audio is held in hand and transcribed the moment the
    /// model lands. (Apple-in-process path only; cloud providers never enter it.)
    case preparingVoice(progress: Double?)
    case error(AppError)

    static func == (lhs: InAppAudioRecorderState, rhs: InAppAudioRecorderState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.processing, .processing):
            return true
        case (.recording(let a), .recording(let b)):
            return a == b
        case (.preparingVoice(let a), .preparingVoice(let b)):
            return a == b
        case (.error(let a), .error(let b)):
            return a.errorCode == b.errorCode
        default:
            return false
        }
    }
}

/// In-app mic recorder. `@MainActor @Observable` so SwiftUI views can bind
/// to `state` directly without an `@Published` Combine bridge.
@MainActor
@Observable
final class InAppAudioRecorder {
    /// Current state — view binds to this and renders mic button / spinner / bubble.
    private(set) var state: InAppAudioRecorderState = .idle

    /// Terminal-result hook for the DURATION-CAP auto-stop path (Part 1e). When
    /// the recorder hits `Constants.maxAudioDuration` it stops itself and runs
    /// the STT round-trip internally — but a mic-tap stop returns its result to
    /// the view via `stopAndUpload()`, whereas an auto-stop has no caller to hand
    /// the result to. Without this hook the capped capture's transcript was
    /// silently discarded (never reached the composer). The host (`ContentView`)
    /// assigns this to route an auto-stop into the same success handler as the
    /// mic-tap path, so a capped recording POPULATES the field rather than
    /// vanishing. Default nil → standalone use (previews/tests) just drops it.
    var onAutoStopResult: ((Result<String, AppError>) -> Void)?

    /// A Coordinator draft has no direct recipient. Parking a failed
    /// transcription in the normal Chat queue could later hand those words
    /// to a completely unrelated gateway via its retry button.
    let savesChatRetry: Bool

    /// One identity for the transcription file and any recoverable failure.
    private struct VoiceCapture: Sendable {
        let id = UUID()
        let audio: Data
        let transcriptionFileURL: URL

        init(_ compressed: CompressionResult) {
            audio = compressed.data
            transcriptionFileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("conduck-inapp-\(id.uuidString).\(compressed.format.fileExtension)")
        }
    }

    #if CONDUCK_TESTING
    /// Substitute the microphone and the provider independently. The provider
    /// receives the real temporary file, with production cleanup on every exit.
    var capturedAudioForTesting: Data?
    var transcriptionHopForTesting: (@MainActor (URL) async -> Result<String, AppError>)?

    /// Inject an isolated queue to keep tests outside the user's App Group.
    var retryLaneForTesting: PendingRetryStore?

    /// Stands in for the Speech-Recognition TCC verdict the start path reads.
    /// `VoicePermissions.ensureSpeechRecognitionForActiveProvider()` never
    /// PROMPTS under XCTest — it returns the machine's live status — so on any
    /// device or CI image whose row for this bundle is `denied` or
    /// `restricted`, `startRecording()` bails before the microphone seam it
    /// sits above and every ordering claim past that line silently becomes a
    /// failure about the machine. Pinning the verdict makes those cases say
    /// what they are about.
    var speechAuthorizationForTesting: SFSpeechRecognizerAuthorizationStatus?

    /// A real CarPlay session is unavailable to the test host.
    var carPlaySessionActiveForTesting: Bool?
    var microphoneStartForTesting: (@MainActor () async -> Bool)?

    func _failRecordingForTesting() {
        handleUnexpectedRecordingFailure()
    }

    @discardableResult
    func _finishCaptureForTesting() async -> Result<String, AppError> {
        await runProcessingTask()
    }
    #endif

    /// True while CarPlay holds this process's microphone and its shared
    /// `AVAudioSession`. False on every other platform, where there is no car
    /// session and no session to share.
    private var carPlayHoldsMicrophone: Bool {
        #if os(iOS)
        #if CONDUCK_TESTING
        if let pinned = carPlaySessionActiveForTesting { return pinned }
        #endif
        return CarPlayRecordingService.anySessionActive
        #else
        return false
        #endif
    }

    private var retryLane: PendingRetryStore {
        #if CONDUCK_TESTING
        return retryLaneForTesting ?? PendingRetryStore.shared
        #else
        return PendingRetryStore.shared
        #endif
    }

    nonisolated private static let log = Logger(
        subsystem: Constants.identityNamespace, category: "InAppCapture"
    )

    /// Underlying capture engine. Composed (not inherited) so the
    /// AudioRecorder's `ObservableObject`-based timer callbacks stay in
    /// their existing shape without leaking into this view-facing API.
    private let recorder = AudioRecorder()

    /// In-flight post-stop STT round-trip. Stored so the composer's stall
    /// affordance can cancel a hung transcription via `cancelProcessing()`;
    /// nil outside `.processing`.
    private var processingTask: Task<Result<String, AppError>, Never>?

    /// True between `startRecording()`'s entry and the moment `state` is claimed
    /// (`= .recording`) — there's an `await recorder.startRecording()` gap (mic
    /// permission prompt / engine spin-up) where `state` is still `.idle`. Guards
    /// re-entry on a rapid double-tap (the `.idle` guard alone would let a second
    /// tap fire a second `recorder.startRecording()` during that gap), and it
    /// makes `isActivelyRecording` cover that entire startup window.
    private var isStarting = false

    init(savesChatRetry: Bool = true) {
        self.savesChatRetry = savesChatRetry
        #if os(macOS) || os(iOS)
        // Let playback on every surface see a live composer capture.
        SpeechExclusivity.shared.register(recordingAuthority: self)
        #endif
        // Bridge the AudioRecorder's "finished" callback into our state
        // machine. Auto-stop (cap fired) goes straight to processing; the
        // view treats that as an implicit "stopped & uploading."
        recorder.onRecordingFinished = { [weak self] wasAutoStopped in
            guard let self else { return }
            if wasAutoStopped {
                Task { @MainActor in
                    // Auto-stop has no interactive caller to receive the result,
                    // so forward it via `onAutoStopResult` (Part 1e) — the host
                    // routes it into the same handler as a mic-tap stop, which
                    // POPULATES the composer field instead of discarding it.
                    let result = await self.runProcessingTask()
                    self.onAutoStopResult?(result)
                }
            }
            // User-initiated stops are driven through `stopAndUpload()` —
            // that path handles its own state transitions.
        }
        recorder.onRecordingFailed = { [weak self] in
            Task { @MainActor in self?.handleUnexpectedRecordingFailure() }
        }
    }

    /// A HAL-aborted capture (delegate `successfully: false`) with no user stop.
    /// It must not strand this recorder in `.recording` — the composer would
    /// hang on a recording UI over a dead microphone.
    private func handleUnexpectedRecordingFailure() {
        guard case .recording = state else { return }
        state = .error(.audioMissingData)
    }

    // MARK: - Public API

    /// Begin recording. Transitions `state` to `.recording(startedAt:)` on
    /// success, `.error(...)` on permission / engine / mic-busy failure.
    func startRecording() async {
        guard case .idle = state, !isStarting, !Task.isCancelled else { return }
        // Hold a "starting" claim across the async gap below — `state` stays
        // `.idle` until `recorder.startRecording()` returns, so without this a
        // rapid double-tap would fire a second capture, and audio could start in
        // the gap before `.recording` is set. Reset on EVERY exit path.
        isStarting = true
        defer { isStarting = false }

        // Mic wins: a new capture invalidates any staged read-aloud one-shot
        // (a notification-tap request still pending when the user starts the
        // composer mic would otherwise auto-speak OVER the live recording when
        // the thread's messages refresh). Mirrors the Watch's clear-on-capture.
        AutoSpeakMailbox.shared.clear()

        #if !os(watchOS)
        // Speech-Recognition preflight (A fallback). Catches existing users,
        // onboarding-skippers, restored installs, and stale TCC: if Apple
        // on-device STT is active AND Speech Recognition is `.notDetermined`,
        // prompt BEFORE entering the recording state — a denial never wastes a
        // recording. Cloud providers no-op. A determined `.denied`/`.restricted`
        // surfaces the existing `speechPermissionDenied` banner and bails
        // without recording; `.authorized` / just-granted proceeds.
        let speechStatus: SFSpeechRecognizerAuthorizationStatus
        #if CONDUCK_TESTING
        if let pinned = speechAuthorizationForTesting {
            speechStatus = pinned
        } else {
            speechStatus = await VoicePermissions.ensureSpeechRecognitionForActiveProvider()
        }
        #else
        speechStatus = await VoicePermissions.ensureSpeechRecognitionForActiveProvider()
        #endif
        // A composer can disappear while the system permission sheet is up.
        // Its cancelled task no longer has a surface that can stop the mic.
        guard !Task.isCancelled else { return }
        if speechStatus == .denied || speechStatus == .restricted {
            state = .error(.speechPermissionDenied)
            return
        }
        #endif

        #if os(macOS)
        // macOS has no audio-session arbitration: acquire the cross-process mic
        // lease BEFORE the input comes up, so this recorder and the menu-bar
        // `DictationService` (separate `AVAudioRecorder` instances) can't
        // double-start the mic — the HAL "there already is a thread" / error-35
        // path. Excluding self by identity; a live capture is sacred, so a
        // SECOND start is refused, never the first.
        guard SpeechExclusivity.shared.acquireMicLease(excluding: self) else {
            state = .error(.audioMicBusy)
            return
        }
        #endif

        #if os(iOS)
        // A live car session owns the shared AVAudioSession. CarPlay stays
        // outside SpeechExclusivity, so consult its process-wide mirror here.
        guard !carPlayHoldsMicrophone else {
            state = .error(.audioMicBusy)
            return
        }
        #endif

        #if os(macOS) || os(iOS)
        // Silence playing replies before the microphone opens.
        SpeechExclusivity.shared.claim(nil)
        #endif

        do {
            // Honor the start result: a `false` return / `.recordingFailed` means
            // the HAL rejected the start — surface an error instead of a fake
            // `.recording` that would capture nothing.
            #if CONDUCK_TESTING
            let started: Bool
            if let stub = microphoneStartForTesting {
                started = await stub()
            } else {
                started = try await recorder.startRecording()
            }
            #else
            let started = try await recorder.startRecording()
            #endif
            guard started else {
                state = .error(.audioMissingData)
                return
            }
        } catch let error as AudioRecorderError {
            // Mic permission denied or engine failure — surface as the
            // closest AppError so UI maps to the same banner taxonomy.
            switch error {
            case .permissionDenied:
                state = .error(.audioInvalid)
            case .recordingFailed:
                state = .error(.audioMissingData)
            case .microphoneBusy:
                // The same verdict the pre-prompt gate above raises, because it
                // is the same fact discovered one suspension later: the car took
                // the session while the permission sheet stood.
                state = .error(.audioMicBusy)
            }
            return
        } catch {
            state = .error(.unknown(error))
            return
        }

        // STABLE start instant — the `mm:ss` display ticks inside the indicator's
        // leaf `TimelineView`, so `state` no longer mutates every 0.1s (which was
        // re-laying-out the chat pane and freezing macOS).
        state = .recording(startedAt: Date())
    }

    /// Stop recording and run the STT round-trip. Returns the transcript
    /// text on success, or the typed error. View calls this from the mic
    /// button's "stop" tap; auto-stop (cap fired) goes through the same
    /// downstream path internally.
    @discardableResult
    func stopAndUpload() async -> Result<String, AppError> {
        guard case .recording = state else {
            return .failure(.audioMissingData)
        }
        return await runProcessingTask()
    }

    /// Cancel a hung post-stop transcription (the composer's stall affordance,
    /// shown after `Constants.transcribeStallHintDelay`). Cooperative —
    /// URLSession requests and the retry loop's backoff sleeps both observe
    /// cancellation; `finishAndUpload` maps a cancelled run to `.idle` (no
    /// error banner, no retry save — the user chose to abandon the capture).
    func cancelProcessing() {
        processingTask?.cancel()
    }

    /// Cancel an in-flight recording without uploading.
    func cancelRecording() {
        recorder.cancelRecording()
        state = .idle
    }

    /// Reset from `.error(...)` back to `.idle` so the user can try again.
    func dismissError() {
        if case .error = state {
            state = .idle
        }
    }

    // MARK: - Private

    private func runProcessingTask() async -> Result<String, AppError> {
        // Single-flight: a duration-cap auto-stop and a near-simultaneous manual
        // Stop tap can both reach here. Join the in-flight run instead of firing
        // a second STT round-trip (double upload + double state churn).
        if let inFlight = processingTask {
            return await inFlight.value
        }
        let task = Task { await self.finishAndUpload() }
        processingTask = task
        let result = await task.value
        // Only clear OUR handle — a cancelled run resuming late must not null
        // a newer run's handle (that would silently disable its stall-Cancel).
        if processingTask == task {
            processingTask = nil
        }
        return result
    }

    private func finishAndUpload() async -> Result<String, AppError> {
        state = .processing

        #if CONDUCK_TESTING
        let recorded = capturedAudioForTesting ?? recorder.stopRecording()
        #else
        let recorded = recorder.stopRecording()
        #endif

        guard let audioData = recorded, !audioData.isEmpty else {
            state = .error(.audioMissingData)
            return .failure(.audioMissingData)
        }

        // Compression can fall back to the original container. Use the
        // reported format for the scratch file either way.
        let capture = VoiceCapture(await AudioCompressor.compress(audioData))
        let audioFileURL = capture.transcriptionFileURL
        // ONE owner for that file, declared with it. Every exit below
        // passes through here, the write's own failure included — that is
        // the path that strands a partial file, and the generic scratch
        // sweeper would not reclaim one for 24 hours.
        defer { try? FileManager.default.removeItem(at: audioFileURL) }
        do {
            // Atomic, so a refused write leaves no half-written audio for a
            // retry to transcribe.
            try capture.audio.write(to: audioFileURL, options: [.atomic])
        } catch {
            state = .error(.audioMissingData)
            return .failure(.audioMissingData)
        }

        #if CONDUCK_TESTING
        if let hop = transcriptionHopForTesting {
            let recognized = await hop(audioFileURL)
            return await settle(recognized, capture: capture, preferredLanguage: nil)
        }
        #endif

        // Fetch settings on demand — the API key can rotate between sessions.
        // ATOMIC snapshot: pull (presetID, apiKey, provider)
        // in a single actor hop so a concurrent preset switch can't produce
        // a key/provider mismatch.
        let snapshot = await SettingsManager.shared.activeSTTSnapshot()
        let preferredLanguage = await SettingsManager.shared.getPreferredLanguage()

        // Freeze the Apple engine and language once for both the model
        // installation and transcription, even if Settings changes mid-call.
        let isAppleInProcess = snapshot.provider.transport == .inProcess
        #if !os(watchOS)
        let frozenEngine: AppleOnDeviceEngineMode? = isAppleInProcess
            ? await SettingsManager.shared.getAppleOnDeviceEngineMode()
            : nil
        #else
        let frozenEngine: AppleOnDeviceEngineMode? = nil
        #endif

        // An unreadable key may become available later. A missing key
        // requires configuration and must not leave a recording behind.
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
            state = .error(.sttMissingAPIKey)
            return .failure(.sttMissingAPIKey)
        case .unreadable:
            await preserveForRetry(
                error: .sttKeyUnreadable,
                capture: capture,
                preferredLanguage: preferredLanguage
            )
            state = .error(.sttKeyUnreadable)
            return .failure(.sttKeyUnreadable)
        }

        // Install a missing on-device voice model while the same recording
        // is available, and surface progress directly in the composer.
        #if !os(watchOS)
        if let engine = frozenEngine,
           !(await AppleModelInstaller.isReady(engine: engine, language: preferredLanguage)) {
            state = .preparingVoice(progress: nil)
            do {
                try await AppleModelInstaller.install(engine: engine, language: preferredLanguage) { [weak self] fraction in
                    // Only advance progress while still preparing — a late KVO
                    // callback must not clobber a terminal state.
                    guard let self else { return }
                    if case .preparingVoice = self.state {
                        self.state = .preparingVoice(progress: fraction)
                    }
                }
            } catch {
                let mapped = (error as? AppError) ?? .appleSpeechModelNotInstalled
                let surfaced: AppError = (mapped.errorCode == AppError.appleSpeechLanguageUnsupported.errorCode)
                    ? .appleSpeechLanguageUnsupported
                    : .appleSpeechModelNotInstalled
                state = .error(surfaced)
                return .failure(surfaced)
            }
            // Back to the transcribe phase — the model is now installed.
            state = .processing
        }
        #endif

        let recognized: Result<String, AppError>
        do {
            let response: STTResponse
            #if !os(watchOS)
            if let engine = frozenEngine {
                // Engine-EXPLICIT Apple path — install-engine == transcribe-engine
                // (can't re-read a different persisted engine). `STTClient`'s own
                // `defer` doesn't run here; this method's single owner does.
                response = try await AppleSpeechRunner.transcribe(
                    audioFileURL: audioFileURL,
                    language: preferredLanguage,
                    engine: engine
                )
            } else {
                response = try await STTClient.shared.transcribe(
                    audioFileURL: audioFileURL,
                    apiKey: apiKey,
                    language: preferredLanguage,
                    provider: snapshot.provider,
                    customModel: snapshot.customModel,
                    customConfig: snapshot.customConfig
                )
            }
            #else
            response = try await STTClient.shared.transcribe(
                audioFileURL: audioFileURL,
                apiKey: apiKey,
                language: preferredLanguage,
                provider: snapshot.provider,
                customModel: snapshot.customModel,
                customConfig: snapshot.customConfig
            )
            #endif

            recognized = .success(response.text)

        } catch let error as AppError {
            recognized = .failure(error)

        } catch {
            if Task.isCancelled || error is CancellationError {
                state = .idle
                return .failure(.unknown(CancellationError()))
            }
            state = .error(.unknown(error))
            return .failure(.unknown(error))
        }
        return await settle(recognized, capture: capture, preferredLanguage: preferredLanguage)
    }

    /// The ONE place a recognized — or refused — transcript becomes this
    /// recorder's answer, so the real provider and the test stub cannot settle a
    /// capture on different terms: the silence check, the cancel check, the
    /// retry preservation, and the state the composer renders.
    private func settle(
        _ recognized: Result<String, AppError>,
        capture: VoiceCapture,
        preferredLanguage: String?
    ) async -> Result<String, AppError> {
        // The user can cancel after a request has reached the provider.
        // Ignore the result in that case, including a late success.
        if Task.isCancelled {
            state = .idle
            return .failure(.unknown(CancellationError()))
        }
        switch recognized {
        case .success(let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                state = .error(.noSpeechDetected)
                return .failure(.noSpeechDetected)
            }
            CompletionFeedbackPlayer.play(mode: "sound")
            state = .idle
            return .success(text)

        case .failure(let error):
            await preserveForRetry(
                error: error,
                capture: capture,
                preferredLanguage: preferredLanguage
            )
            state = .error(error)
            return .failure(error)
        }
    }

    private func preserveForRetry(
        error: AppError,
        capture: VoiceCapture,
        preferredLanguage: String?
    ) async {
        guard savesChatRetry, error.shouldPreserveForRetry else { return }
        let metadata = PendingRetryMetadata(
            id: capture.id,
            createdAt: Date(),
            audioFileURL: capture.transcriptionFileURL,
            preferredLanguage: preferredLanguage,
            attemptCount: 1,
            lastErrorCode: error.errorCode,
            destination: .chat
        )
        do {
            try await retryLane.save(audioData: capture.audio, metadata: metadata)
        } catch {
            // Keep the original transcription error visible. Never include a
            // file path, transcript or provider response in diagnostics.
            Self.log.error("Unable to preserve a recording for transcription retry")
        }
    }
}

#if os(macOS) || os(iOS)
extension InAppAudioRecorder: RecordingExclusivityAuthority {
    /// Mic-authority view for the speech-exclusivity bus. True while the
    /// capture is STARTING or actively recording — NOT during `.processing` (the
    /// mic is released by then, so a reply may speak) and never on `.idle`/
    /// `.error`. Folds in `isStarting` so the startup gap is covered. Mirrors
    /// `DictationService.isActivelyRecording`.
    var isActivelyRecording: Bool {
        if isStarting { return true }
        if case .recording = state { return true }
        return false
    }
}
#endif
