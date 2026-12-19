// SPDX-License-Identifier: Apache-2.0

// A sentence is provisional until the next one starts. Never send a partial
// word, Markdown target or open formula to a voice provider. Keep a raw
// watermark so a delayed callback or an ordinary JSON answer can supply the
// exact remainder, without matching on lossy, sanitized speech.
import Foundation
import NaturalLanguage

@MainActor
struct ReplySpeechSegmenter {
    private var received = ""
    private var emittedBytes = 0
    private var chunks = 0
    private var closed = false
    private var scans = 0
    private var awaitingLookahead = false

    // Spend a bounded amount of work speculating on hostile token streams.
    // Leave slots in the normal paid-request budget for the validated tail.
    nonisolated static let earlyLimit = 8_192
    private static let targets = [4, 48, 96, 180, 320]
    private static let stops = ".!?。！？؟։।…"
    private static let titles: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "sra.", "srta.", "dra.",
        "e.g.", "i.e.", "vs.", "z.b.", "пр.", "г.", "т.е."
    ]

    mutating func append(_ rawDelta: String) -> [String] {
        guard !closed, chunks < Self.targets.count, scans < 80, !rawDelta.isEmpty,
              received.utf8.count < Self.earlyLimit else { return [] }
        let space = Self.earlyLimit - received.utf8.count
        // Never split a scalar in a copied prefix. A huge event can wait
        // for validation, including all of its remaining deltas.
        guard rawDelta.utf8.count <= space else { scans = 80; return [] }
        received += rawDelta
        let punctuation = rawDelta.contains { Self.stops.contains($0) || $0.isNewline }
        guard punctuation || awaitingLookahead else { return [] }
        awaitingLookahead = punctuation || rawDelta.allSatisfy(\.isWhitespace)
        let pending = String(decoding: received.utf8.dropFirst(emittedBytes), as: UTF8.self)
        scans += 1
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = pending
        var boundaries = Set<String.Index>()
        tokenizer.enumerateTokens(in: pending.startIndex..<pending.endIndex) { range, _ in
            boundaries.insert(range.lowerBound)
            return boundaries.count < 64
        }
        // Some tokenizer versions join a Japanese sentence to a following
        // opening quote. Observe CJK stops explicitly, including any closing
        // quotes. Wait for one more character before releasing them.
        for i in pending.indices where "。！？".contains(pending[i]) {
            var next = pending.index(after: i)
            while next < pending.endIndex, "」』”’".contains(pending[next]) {
                next = pending.index(after: next)
            }
            if next < pending.endIndex { boundaries.insert(next) }
            if boundaries.count >= 128 { break }
        }
        var output = [String]()
        var start = pending.startIndex
        // Cap rescans of ambiguous structural prefixes across the whole
        // reply, including hundreds of sentence-like lines in a code block.
        for end in boundaries.sorted() where start < end {
            guard scans < 80 else { break }
            scans += 1
            let candidate = pending[start..<end]
            guard candidate.utf8.count >= Self.targets[chunks],
                  Self.canRelease(candidate) else { continue }
            let spoken = ReplySanitizer.spoken(String(candidate))
            guard !spoken.isEmpty, spoken.count >= Self.targets[chunks] || spoken.contains(where: {
                "。！？؟।".contains($0)
            }) else { continue }
            // The voice is selected once, from the first batch. Keep a
            // short Latin greeting with its context so language detection
            // has the minimum sample it expects, even on a different locale.
            if chunks == 0 && Self.needsMoreContext(spoken) { continue }
            output.append(spoken)
            emittedBytes += candidate.utf8.count
            chunks += 1
            start = end
            if chunks == Self.targets.count { break }
        }
        return output
    }

    private static func needsMoreContext(_ text: String) -> Bool {
        var letters = 0
        for scalar in text.unicodeScalars where CharacterSet.letters.contains(scalar) {
            if scalar.value > 0x024F && !(0x1E00...0x1EFF).contains(scalar.value) { return false }
            letters += 1
            if letters >= SpeechLanguageDetector.minimumLatinLetters { return false }
        }
        return true
    }

    private static func canRelease(_ fragment: Substring) -> Bool {
        let text = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = text.last, stops.contains(last) || "”’»」』\"".contains(last) else { return false }
        if last == "." {
            let word = text.split(whereSeparator: \.isWhitespace).last?.lowercased() ?? ""
            if titles.contains(word) || word.count == 2 && word.first?.isLetter == true { return false }
        }
        // Deliberately defer ambiguous constructs. Counting only on an
        // already bounded sentence candidate avoids unbounded backtracking.
        if text.contains("```") || text.contains("~~~") || text.contains("](") ||
            text.contains("]:") || text.contains("://") { return false }
        var brackets = [Character]()
        var ticks = false
        var dollars = 0
        for c in text {
            switch c {
            case "[", "(": brackets.append(c)
            case "]": if brackets.popLast() != "[" { return false }
            case ")": if brackets.popLast() != "(" { return false }
            case "`": ticks.toggle()
            case "$": dollars += 1
            default: break
            }
        }
        let doubleDelimiters = text.components(separatedBy: "$$").count - 1
        return brackets.isEmpty && !ticks && dollars.isMultiple(of: 2) && doubleDelimiters.isMultiple(of: 2)
    }

    /// The caller supplies exactly the validated assistant message. The
    /// prefix may be shorter because the network delivery queue can race
    /// persistence. Never restart speech when those two sources disagree.
    mutating func finish(_ validatedReply: String) throws -> [String] {
        guard !closed else { return [] }
        closed = true
        guard validatedReply.utf8.starts(with: received.utf8.prefix(emittedBytes)) else {
            throw AppError.remoteAgentStreamInterrupted
        }
        let bounded = ReplySanitizer.boundedSpokenInput(validatedReply)
        guard emittedBytes <= bounded.utf8.count else { return [] }
        let tail = String(decoding: bounded.utf8.dropFirst(emittedBytes), as: UTF8.self)
        let spoken = ReplySanitizer.spoken(tail)
        guard !spoken.isEmpty else { return [] }
        #if os(watchOS)
        var policy = SpeechSegmentationPolicy.wristConservative
        #else
        var policy = SpeechSegmentationPolicy.standard
        #endif
        policy.maxChunks -= chunks
        return SpeechSegmenter.segments(for: spoken, policy: policy)
    }
}
