// SPDX-License-Identifier: Apache-2.0

// Protect equations before Markdown consumes their escapes, stars and subscripts.
// Textual's math extension runs *after* Markdown, so only pass it one isolated,
// literal expression at a time. Leave the stored reply, copying and the
// rest of the Markdown document (including its single selection context) alone.
// The Watch can style the surrounding prose while the equations are masked.

import Foundation
import SwiftUI
import Textual
@_spi(Textual) import SwiftUIMath

@MainActor
struct ReplyMathParser: MarkupParser {
    let plainText: Bool
    private let stylePlainText: (@MainActor (String) -> AttributedString)?

    init(plainText: Bool = false, stylePlainText: (@MainActor (String) -> AttributedString)? = nil) {
        self.plainText = plainText
        self.stylePlainText = stylePlainText
    }

    /// Reuse delimiter recognition without constructing a single attachment.
    /// Keep simple arithmetic and numeric fractions. Reading out a TeX macro
    /// or guessing the meaning of a compound expression is worse than a cue.
    static func speechText(_ text: String) -> String {
        let expressions = spans(in: text)
        guard !expressions.isEmpty else { return text }
        let cue = String(localized: "speech.math.formula", defaultValue: "formula",
                         bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        var output = ""
        var start = text.startIndex
        for expression in expressions {
            output += text[start..<expression.range.lowerBound]
            let value = expression.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if let fraction = value.wholeMatch(of: #/\\frac\{([0-9]+)\}\{([0-9]+)\}/#) {
                output += "\(fraction.1)/\(fraction.2)"
            } else if value.utf8.count <= 64,
                      value.wholeMatch(of: #/[a-zA-Z0-9+\-−×÷=., ]+/#) != nil {
                output += value
            } else {
                output += " \(cue) "
            }
            start = expression.range.upperBound
        }
        output += text[start...]
        return output
    }

    private func prose(_ text: String) -> AttributedString {
        if plainText {
            // The styled Watch path hides link targets after identifying code,
            // so an expression such as `array[i](x)` keeps its brackets.
            return stylePlainText?(text) ?? AttributedString(ReplySanitizer.linkCollapsed(text))
        }
        let parser = AttributedStringMarkdownParser(baseURL: nil)
        let document = (try? parser.attributedString(for: text)) ?? AttributedString(text)
        guard text.contains("```") || text.contains("~~~") else { return document }
        // A fence we did not isolate (inside a quote or beyond the reply's
        // budget) must not enter Textual's separate fence renderer unchecked.
        return document.transformingAttributes(\.presentationIntent) { intent in
            guard var value = intent.value, case .codeBlock(let language) = value.components.first?.kind,
                  language?.lowercased() == "math" else { return }
            value.components[0].kind = .codeBlock(languageHint: nil)
            intent.value = value
        }
    }

    func attributedString(for input: String) -> AttributedString {
        let spans = Self.spans(in: input)
        guard !spans.isEmpty else { return prose(input) }

        // A per-parse token cannot be impersonated by a Markdown character entity.
        // Never allow a token to change a URL or disappear in a reference definition.
        let token = UUID().uuidString
        var masked = ""
        var start = input.startIndex
        for span in spans {
            masked += input[start..<span.range.lowerBound]
            masked += token
            start = span.range.upperBound
        }
        masked += input[start...]
        let document = prose(masked)
        var output = AttributedString()
        var index = 0
        for run in document.runs {
            let text = String(document[run.range].characters)
            guard text.contains(token) else {
                output.append(document[run.range])
                continue
            }
            guard run.link == nil, run.imageURL == nil else { return prose(input) }
            // Markdown can recognize a nested fence (e.g. "> ~~~txt") that
            // the source scanner missed. Restore its literal code, never the
            // object replacement character used for a math attachment.
            let isCode: Bool
            if case .codeBlock = run.presentationIntent?.components.first?.kind {
                isCode = true
            } else {
                isCode = run.inlinePresentationIntent?.contains(.code) == true
            }
            let attributes = run.attributes
            var tail = text[...]
            while let match = tail.range(of: token) {
                guard index < spans.count else { return prose(input) }
                let span = spans[index]
                index += 1
                let before = tail[..<match.lowerBound]
                output.append(AttributedString(String(before), attributes: attributes))
                tail = tail[match.upperBound...]
                if !isCode,
                   !(plainText && span.containsPath),
                   let attachment = span.attachment() {
                    if span.display && !plainText && !before.isEmpty {
                        output.append(AttributedString("\n", attributes: attributes))
                    } else if before.isEmpty && output.characters.last == "\u{FFFC}" {
                        // Equal adjacent attachments would coalesce into one
                        // attributed run and Textual draws one image per run.
                        output.append(AttributedString(span.display ? "\n" : "\u{200B}", attributes: attributes))
                    }
                    var formula = AttributedString("\u{FFFC}", attributes: attributes)
                    formula.textual.attachment = attachment
                    output.append(formula)
                    if span.display && !plainText && !tail.isEmpty {
                        output.append(AttributedString("\n", attributes: attributes))
                    }
                } else {
                    let literal = plainText ? span.wristFallback(in: input) : String(input[span.range])
                    output.append(AttributedString(literal, attributes: attributes))
                }
            }
            output.append(AttributedString(String(tail), attributes: attributes))
        }
        return index == spans.count ? output : prose(input)
    }
}

private extension ReplyMathParser {
    struct Span {
        let range: Range<String.Index>
        let body: Substring
        let display: Bool

        // A radical index followed by parentheses or [a+b](x+y) is math.
        // A path or URL masquerading as part of the formula still needs the
        // wrist's link-label policy. The body excludes the outer \[ delimiter,
        // which would otherwise be mistaken for the start of the link.
        var containsPath: Bool {
            guard body.contains("](") else { return false }
            return body.contains(#/\]\(\s*(?:[~/]|\.{1,2}/|[A-Za-z][A-Za-z0-9+.\-]*:|[^()\s]*\.[a-zA-Z]{2,6}\))/#)
        }

        func wristFallback(in input: String) -> String {
            guard !body.isEmpty else { return ReplySanitizer.linkCollapsed(String(input[range])) }
            return String(input[range.lowerBound..<body.startIndex])
                + ReplySanitizer.linkCollapsed(String(body))
                + String(input[body.endIndex..<range.upperBound])
        }

        @MainActor
        func attachment() -> AnyAttachment? {
            guard body.utf8.count <= 4_096 else { return nil }
            let source = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty, Self.safeToParse(source) else { return nil }

            // Escape the entire formula as literal Markdown. Check the returned
            // attachment's source too, so no partial match can change the math.
            let delimiter = display ? "$$" : "$"
            let wrapped = delimiter + source + delimiter
            var escaped = ""
            for scalar in wrapped.unicodeScalars {
                switch scalar.value {
                case 33...47, 58...64, 91...96, 123...126: escaped += "\\"
                default: break
                }
                escaped.unicodeScalars.append(scalar)
            }
            let parser = AttributedStringMarkdownParser(
                baseURL: nil, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace),
                syntaxExtensions: [.math]
            )
            // Textual creates this attachment only after MathComplexity accepts
            // the expression. Its renderer returns zero bounds on a parse error.
            // Check with the same typesetter AFTER that gate so an unknown command
            // shows its source instead of silently vanishing from the answer.
            guard let parsed = try? parser.attributedString(for: escaped),
                  let math = parsed.textual.attachment, math.description == wrapped else { return nil }
            let size = Math.typographicBounds(
                for: source, fitting: .unspecified,
                font: .init(name: .latinModern, size: 20), style: display ? .display : .text
            ).size
            return size.width > 0 && size.height > 0 ? math : nil
        }

        // The fork caps grouping depth. Also bound unbraced chains and avoid
        // asking the typesetter to lay out missing arguments. Textual can produce
        // a positive width even for a fraction with an empty denominator.
        private static func safeToParse(_ source: String) -> Bool {
            var commands = 0
            var arguments = 0
            var groups = [Int]()
            var brackets = [Character]()
            var textDepth: Int?
            var scripts = 0
            var i = source.startIndex
            while i < source.endIndex {
                let c = source[i]
                i = source.index(after: i)
                if c.isWhitespace { continue }
                switch c {
                case "\\":
                    commands += 1
                    guard commands <= 64, i < source.endIndex else { return false }
                    let word = source[i...].prefix { $0.isASCII && $0.isLetter }
                    i = word.isEmpty ? source.index(after: i) : word.endIndex
                    arguments = max(0, arguments - 1)
                    switch word {
                    case "frac", "dfrac", "tfrac", "binom": arguments += 2
                    // The pinned parser can read past the end of an incomplete
                    // optional alignment; keep continued fractions literal.
                    case "cfrac": return false
                    case "sqrt", "overline", "underline", "hat", "vec", "bar": arguments += 1
                    case "text":
                        guard source[i...].first == "{" else { return false }
                        if textDepth == nil { textDepth = groups.count + 1 }
                        arguments += 1
                    default: break
                    }
                case "{":
                    if arguments > 0, source[i...].first(where: { !$0.isWhitespace }) == "}" {
                        return false
                    }
                    groups.append(max(0, arguments - 1))
                    arguments = 0
                case "}":
                    guard arguments == 0, !groups.isEmpty else { return false }
                    if textDepth == groups.count { textDepth = nil }
                    arguments = groups.removeLast()
                case "^", "_":
                    scripts += 1
                    guard scripts <= 128, arguments == 0 else { return false }
                    arguments = 1
                default:
                    // The pinned math parser silently drops unrecognized symbols
                    // outside of \text. Prefer literal source to a changed answer.
                    if textDepth == nil {
                        guard c.isASCII, !"$%#~'".contains(c) else { return false }
                        if c == "(" || c == "[" { brackets.append(c) }
                        if c == ")" || c == "]" {
                            guard brackets.popLast() == (c == ")" ? "(" : "[") else { return false }
                        }
                    }
                    arguments = max(0, arguments - 1)
                }
            }
            return groups.isEmpty && brackets.isEmpty && arguments == 0
        }
    }

    struct Opening {
        let start: String.Index
        let content: String.Index
        let close: String
        let display: Bool
    }

    /// One forward scan. A missing closer never searches the same suffix again.
    /// Cap the number of typesetting operations even for thousands of tiny spans.
    static func spans(in text: String) -> [Span] {
        guard text.contains("$") || text.contains("\\") ||
              text.contains("```") || text.contains("~~~") else { return [] }
        var result: [Span] = []
        var pending: Opening?
        var fence: (marker: Character, width: Int, start: String.Index, body: String.Index, math: Bool)?
        var codeTicks = 0
        var lineStart = text.startIndex
        while lineStart < text.endIndex && result.count < 128 {
            let line = text[lineStart...].prefix { !$0.isNewline }
            let nextLine = line.endIndex == text.endIndex ? text.endIndex : text.index(after: line.endIndex)
            defer { lineStart = nextLine }
            let trimmed = line.drop(while: { $0 == " " })
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let run = trimmed.prefix { $0 == marker }
                if run.count >= 3 {
                    let info = trimmed[run.endIndex...].trimmingCharacters(in: .whitespaces)
                    if let open = fence {
                        if marker == open.marker, run.count >= open.width, info.isEmpty {
                            if open.math {
                                result.append(Span(
                                    range: open.start..<line.endIndex, body: text[open.body..<lineStart],
                                    display: true
                                ))
                            }
                            fence = nil
                        }
                    } else {
                        fence = (marker, run.count, lineStart, nextLine, info.lowercased() == "math")
                        pending = nil
                        codeTicks = 0
                    }
                    continue
                }
            }
            guard fence == nil else { continue }
            if trimmed.isEmpty { pending = nil; codeTicks = 0; continue }
            if pending == nil && (line.hasPrefix("    ") || line.hasPrefix("\t")) { continue }

            var bracket: (start: String.Index, count: Int)?
            var i = line.startIndex
            while i < line.endIndex && result.count < 128 {
                let c = line[i]
                let next = line.index(after: i)
                if c == "`" {
                    let ticks = line[i...].prefix { $0 == "`" }
                    if codeTicks == 0 || codeTicks == ticks.count {
                        codeTicks = codeTicks == 0 ? ticks.count : 0
                        pending = nil
                    }
                    i = ticks.endIndex
                    continue
                }
                guard codeTicks == 0 else { i = next; continue }
                if let open = pending, line[i...].hasPrefix(open.close) {
                    let end = line.index(i, offsetBy: open.close.count)
                    if open.close != "$" ||
                        (i > open.content && !line[line.index(before: i)].isWhitespace &&
                         (end == line.endIndex || !line[end].isNumber)) {
                        result.append(Span(
                            range: open.start..<end, body: text[open.content..<i], display: open.display
                        ))
                        pending = nil
                        i = end
                        continue
                    }
                    pending = nil
                }
                if c == "\\", next < line.endIndex {
                    let second = line[next]
                    i = line.index(after: next)
                    if second == "(" || second == "[" {
                        pending = Opening(
                            start: line.index(i, offsetBy: -2), content: i,
                            close: second == "(" ? "\\)" : "\\]", display: second == "["
                        )
                    }
                    continue
                }
                if c == "$", pending == nil, next < line.endIndex {
                    if line[next] == "$" {
                        pending = Opening(start: i, content: line.index(after: next), close: "$$", display: true)
                        i = line.index(after: next)
                        continue
                    } else if !line[next].isWhitespace {
                        pending = Opening(start: i, content: next, close: "$", display: false)
                    }
                }
                if pending == nil, c == "[" { bracket = (i, result.count) }
                if pending == nil, c == "]", let open = bracket {
                    bracket = nil
                    if next < line.endIndex && "([:".contains(line[next]) {
                        // This is a link or image. Keep even dollar signs in its
                        // label and destination out of math recognition.
                        result.removeSubrange(open.count...)
                        if line[next] == "(" {
                            i = line.index(after: next)
                            var depth = 1
                            while i < line.endIndex && depth > 0 {
                                if line[i] == "(" { depth += 1 }
                                if line[i] == ")" { depth -= 1 }
                                i = line.index(after: i)
                            }
                            continue
                        }
                    } else if result.count == open.count {
                        let body = line[line.index(after: open.start)..<i]
                        let value = body.trimmingCharacters(in: .whitespaces)
                        if value.hasPrefix("\\frac") || value.hasPrefix("\\sqrt") ||
                            (value.contains("=") && value.contains("\\text{")) {
                            result.append(Span(range: open.start..<next, body: body, display: true))
                        }
                    }
                }
                i = next
            }
            if pending?.display == false { pending = nil }
        }
        if let fence, fence.math {
            // An unclosed math fence is a partial reply, not executable math.
            result.append(Span(
                range: fence.start..<text.endIndex, body: text[text.endIndex...], display: false
            ))
        }
        // Bound cumulative work, too. Keep rendering prose around long
        // expressions and show excess formulas as literal source.
        var budget = 16_384
        return result.map { span in
            let size = span.body.utf8.count
            guard size <= budget, size <= 4_096 else {
                return Span(range: span.range, body: text[text.endIndex...], display: span.display)
            }
            budget -= size
            return span
        }
    }
}
