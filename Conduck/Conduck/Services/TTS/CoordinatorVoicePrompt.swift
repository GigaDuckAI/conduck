// SPDX-License-Identifier: Apache-2.0

// A Shortcut must return even if the configured voice stalls, another app
// interrupts or the wrist dims. SpeakEngine.cancel drops the ordinary
// completion, so this one-shot waiter settles those paths itself. The caller
// still owns the platform's audio session and live playback permissions.

import Foundation

@MainActor
final class CoordinatorVoicePrompt {
    private let engine: any SpeakEngine
    private var reply: CheckedContinuation<Bool, Never>?
    private var deadline: Task<Void, Never>?
    private var consumed = false
    private var startedPlaying = false
    private(set) var usedFallback = false

    init(engine: any SpeakEngine) { self.engine = engine }

    func play(_ text: String, timeout: Duration = .seconds(14)) async -> Bool {
        guard !consumed, !Task.isCancelled,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        consumed = true
        return await withTaskCancellationHandler {
            await withCheckedContinuation { pending in
                guard !Task.isCancelled else {
                    pending.resume(returning: false)
                    return
                }
                reply = pending
                // This bounded task also keeps a suspended waiter alive if
                // its view goes away while the engine holds weak callbacks.
                deadline = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self.cancel()
                }
                engine.speak(text, sanitize: true, onStateChange: { [weak self] activity in
                    guard let self, self.reply != nil else { return }
                    switch activity {
                    case .startedPlaying: self.startedPlaying = true
                    case .fallbackStarted: self.usedFallback = true
                    }
                }, completion: { [weak self] outcome in self?.finish(outcome) })
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func cancel() {
        consumed = true
        finish(nil)
    }

    private func finish(_ outcome: SpeakTerminal?) {
        guard let pending = reply else { return }
        reply = nil
        deadline?.cancel()
        deadline = nil
        if outcome == nil { engine.cancel() }
        pending.resume(returning: startedPlaying && outcome == .finished)
    }
}
