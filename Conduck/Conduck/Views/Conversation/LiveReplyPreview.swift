// SPDX-License-Identifier: Apache-2.0

// Only complete blocks enter Textual during a turn. Keeping their identities
// stable leaves the growing plain-text tail as the only view to lay out for
// most updates. Final selection, links, code actions and tables belong to the
// durable message, whose parser sees the entire Markdown document.

import SwiftUI
import Textual

struct LiveReplyPreview: View {
    let text: String

    var body: some View {
        let sections = LiveReplySections(text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(sections.closed.indices, id: \.self) { index in
                LiveReplyParagraph(source: sections.closed[index]).equatable()
            }
            if let equation = sections.standaloneEquation {
                // A display equation can finish before the next paragraph.
                // Avoid flashing its source as individual commands arrive.
                if equation.isEmpty { Text(verbatim: "…").foregroundStyle(AppColors.textSecondary) }
                else { LiveReplyParagraph(source: equation).equatable() }
            } else if !sections.tail.isEmpty {
                Text(verbatim: sections.tail)
                    .font(.body)
                    .multilineTextAlignment(.leading)
            }
        }
        .foregroundStyle(AppColors.textPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.disabled)
        .allowsHitTesting(false)
    }
}

private struct LiveReplyParagraph: View, Equatable {
    let source: String

    var body: some View {
        StructuredText(source, parser: LiveReplyParser())
            .appliesUntrustedMarkdownPolicy()
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: LiveReplySections.displayEnd(for: source) == nil ? .leading : .center)
    }
}

/// Remove the actions at their source, including for assistive technology.
/// The ordinary untrusted-markup policy still refuses remote attachments.
@MainActor
struct LiveReplyParser: MarkupParser {
    func attributedString(for input: String) -> AttributedString {
        var result = ReplyMathParser().attributedString(for: input)
        result.link = nil
        result.imageURL = nil
        return result
    }
}

/// A paragraph break is stable once its newline arrives, except inside
/// fences and multi-line expressions. Keep ambiguous input verbatim. Bound
/// the scan and the number of rich views even for hostile gateway output.
struct LiveReplySections {
    static let markupByteLimit = 8 * 1024
    static let blockLimit = 16
    private(set) var closed: [String] = []
    let tail: String

    static func displayEnd(for source: String) -> String? {
        if source.hasPrefix("\\[") { return "\\]" }
        if source.hasPrefix("$$") { return "$$" }
        return nil
    }

    /// nil means ordinary growing text, an empty string means an incomplete
    /// display block. Do not mask prose after an ambiguous or broken opener.
    var standaloneEquation: String? {
        guard closed.count < Self.blockLimit, tail.utf8.count <= Self.markupByteLimit,
              let end = Self.displayEnd(for: tail) else { return nil }
        let content = tail.dropFirst(2)
        if !content.contains(end) { return content.contains("\n\n") ? nil : "" }
        let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasSuffix(end) ? trimmed : nil
    }

    init(_ text: String) {
        var start = text.startIndex
        var cursor = start
        var fence: (marker: Character, width: Int)?
        var equationEnd: String?
        var mathBudget = 64
        while cursor < text.endIndex && closed.count < Self.blockLimit {
            let line = text[cursor...].prefix { !$0.isNewline }
            guard line.endIndex < text.endIndex,
                  text[..<line.endIndex].utf8.count <= Self.markupByteLimit else { break }
            cursor = text.index(after: line.endIndex)
            let content = line.drop(while: { $0 == " " || $0 == "\t" || $0 == ">" })
            if let marker = content.first, marker == "`" || marker == "~" {
                let run = content.prefix { $0 == marker }
                if let open = fence {
                    if marker == open.marker, run.count >= open.width,
                       content[run.endIndex...].allSatisfy(\.isWhitespace) {
                        fence = nil
                    }
                    continue
                }
                if run.count >= 3, equationEnd == nil {
                    fence = (marker, run.count)
                    continue
                }
            }
            guard fence == nil else { continue }
            if line.allSatisfy(\.isWhitespace) {
                guard equationEnd == nil else { continue }
                let paragraph = text[start..<line.startIndex].dropLast()
                if !paragraph.isEmpty { closed.append(String(paragraph)) }
                start = cursor
                continue
            }
            // Count potential formulas too, including legacy bare brackets.
            // The final renderer has its own per-document complexity checks.
            for byte in line.utf8 where byte == 36 || byte == 91 || byte == 92 {
                mathBudget -= 1
            }
            guard mathBudget >= 0 else { break }
            if line.contains("$") || line.contains("\\") {
                Self.trackEquations(in: line, closing: &equationEnd)
            }
        }
        tail = String(text[start...])
    }

    private static func trackEquations(in line: Substring, closing: inout String?) {
        var rest = line
        var ticks = 0
        while let first = rest.first {
            if first == "`" {
                let run = rest.prefix { $0 == "`" }
                if ticks == 0 { ticks = run.count }
                else if run.count == ticks { ticks = 0 }
                rest = rest[run.endIndex...]
            } else if ticks != 0 {
                rest.removeFirst()
            } else if let end = closing, rest.hasPrefix(end) {
                closing = nil
                rest = rest.dropFirst(2)
            } else if first == "\\" {
                if closing == nil {
                    if rest.hasPrefix("\\[") { closing = "\\]" }
                    if rest.hasPrefix("\\(") { closing = "\\)" }
                }
                rest = rest.dropFirst(2)
            } else if closing == nil, rest.hasPrefix("$$") {
                closing = "$$"
                rest = rest.dropFirst(2)
            } else {
                rest.removeFirst()
            }
        }
    }
}
