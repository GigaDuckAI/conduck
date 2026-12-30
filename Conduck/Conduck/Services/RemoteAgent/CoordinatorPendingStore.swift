// SPDX-License-Identifier: Apache-2.0

// A voice clarification belongs to this device and this shortcut. Its unsent
// draft is deliberately outside chat history, the quick-capture pointer and
// the audio retry queue. Losing the cache can cost a question, never a send.

import Darwin
import Foundation

nonisolated struct CoordinatorPendingStore: Sendable {
    // Preserve only local identities when asking to resume. Never copy a
    // previous question, gateway answer or any credential into this cache.
    struct Continuation: Codable, Equatable, Sendable {
        let recipient: String
        let task: CoordinatorTaskRef
    }

    struct Draft: Codable, Equatable, Sendable {
        static let lifetime: TimeInterval = 120
        static let lateReplyGrace: TimeInterval = 10

        let started: Date
        let text: String
        let stamp: Data
        var continuation: Continuation?

        func isLive(at now: Date) -> Bool {
            // A clock set back must not extend or revive a pending command.
            let elapsed = now.timeIntervalSince(started)
            return elapsed >= 0 && elapsed < Self.lifetime
        }
    }

    enum Failure: Error { case busy, corrupt, unavailable }

    private let directory: URL

    init(directory: URL? = nil) {
        #if CONDUCK_TESTING
        let folder = "CoordinatorVoiceTests"
        #else
        let folder = "CoordinatorVoice"
        #endif
        self.directory = directory ?? URL.cachesDirectory.appendingPathComponent(folder, isDirectory: true)
    }

    private var file: URL { directory.appendingPathComponent("draft.json") }

    /// Only a shortcut invocation should create the folder. A sweep that
    /// misses a locked file will try again when this device next wakes.
    var hasFile: Bool { FileManager.default.fileExists(atPath: file.path) }

    /// One non-blocking owner across intents, including a re-entrant lookup.
    /// A competing press is refused immediately. The kernel releases this
    /// hold on process death. Only the data file is atomically replaced, so
    /// every opener locks the same inode.
    func acquire() throws -> Lease {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("voice.lock").path
        let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.unavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw code == EWOULDBLOCK ? Failure.busy : Failure.unavailable
        }
        return Lease(descriptor: descriptor, file: file)
    }

    final class Lease {
        private let descriptor: Int32
        private let file: URL

        fileprivate init(descriptor: Int32, file: URL) {
            self.descriptor = descriptor
            self.file = file
        }

        deinit {
            flock(descriptor, LOCK_UN)
            Darwin.close(descriptor)
        }

        /// A locked device or failed read is different from a missing file.
        /// Never replace an unreadable draft with the second utterance.
        func read() throws -> Draft? {
            let data: Data
            do { data = try Data(contentsOf: file) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
            guard let draft = try? JSONDecoder().decode(Draft.self, from: data),
                  !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  draft.stamp.count == 32 else {
                try discard()
                throw Failure.corrupt
            }
            return draft
        }

        func save(_ draft: Draft) throws {
            // Caches is excluded from backup. No defaults, shared container,
            // Keychain or cloud mirror can carry these words to another device.
            try JSONEncoder().encode(draft).write(to: file, options: [.atomic, .completeFileProtection])
        }

        /// This deletion is the single-use dispatch claim. A missing file
        /// here is a failed claim, even when a previous read succeeded.
        func consume() throws {
            try FileManager.default.removeItem(at: file)
        }

        func discard() throws {
            do { try consume() }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
        }
    }
}
