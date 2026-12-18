// SPDX-License-Identifier: Apache-2.0

// The wrist draws local equations and styles a small subset of Markdown
// with fonts alone. No image loader or link action. A wide equation gets its
// own scroll area instead of expanding the bubble past the right edge.

import SwiftUI
import Textual
@_spi(Textual) import SwiftUIMath

struct WatchReplyText: View, Equatable {
    let text: String
    @ScaledMetric(relativeTo: .caption) private var fontSize: CGFloat = 15
    @Environment(\.displayScale) private var scale

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.text == rhs.text }

    enum Row {
        case prose(Text)
        case equation(String)
    }

    var body: some View {
        let rows = rows()
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows.indices, id: \.self) { index in
                switch rows[index] {
                case .prose(let value):
                    value.fixedSize(horizontal: false, vertical: true)
                case .equation(let latex):
                    WatchDisplayEquation(latex: latex, fontSize: fontSize)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.primary)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // Keep formatting outside equation source, including malformed expressions
    // which fall back to literal text. A bold phrase can span an inline formula.
    @MainActor static func document(for text: String) -> AttributedString {
        let parser = ReplyMathParser(plainText: true) { @MainActor prose in
            WatchReplyProse.style(prose)
        }
        return parser.attributedString(for: text)
    }

    // Only the shared parser can produce a validated math attachment. Its
    // description includes the delimiters. Keep the text runs on either side
    // of an inline equation in a single wrapping SwiftUI Text.
    func rows() -> [Row] {
        let document = Self.document(for: text)
        var rows: [Row] = []
        var line: Text?
        func append(_ value: Text) {
            if let prefix = line { line = Text("\(prefix)\(value)") }
            else { line = value }
        }
        func flush() {
            if let line { rows.append(.prose(line)) }
            line = nil
        }
        var start = document.startIndex
        var afterDisplay = false
        // Keep all styled runs between equations in a single Text, including
        // newlines. The stack supplies just the break next to a display row.
        func appendProse(until end: AttributedString.Index, beforeDisplay: Bool) {
            var part = document[start..<end]
            if afterDisplay, part.characters.first?.isNewline == true {
                part = part[part.characters.index(after: part.startIndex)...]
            }
            if beforeDisplay, part.characters.last?.isNewline == true {
                part = part[..<part.characters.index(before: part.endIndex)]
            }
            if !part.characters.isEmpty { append(Text(AttributedString(part))) }
        }
        for run in document.runs {
            guard let source = run.textual.attachment?.description else { continue }
            let display = source.hasPrefix("$$")
            appendProse(until: run.range.lowerBound, beforeDisplay: display)
            start = run.range.upperBound
            afterDisplay = display
            let n = display ? 2 : 1
            let latex = String(source.dropFirst(n).dropLast(n))
            if !display, let inline = inlineMath(latex) {
                append(inline)
            } else {
                flush()
                rows.append(.equation(latex))
            }
        }
        appendProse(until: document.endIndex, beforeDisplay: false)
        flush()
        return rows
    }

    // Native Text accepts inline images. Match its baseline and display scale,
    // rasterizing only small expressions. Larger ones stay vector and pannable.
    private func inlineMath(_ latex: String) -> Text? {
        let font = Math.Font(name: .latinModern, size: fontSize)
        let bounds = Math.typographicBounds(for: latex, fitting: .unspecified, font: font, style: .text)
        guard bounds.width <= 104, bounds.size.height <= 64 else { return nil }
        let renderer = ImageRenderer(content: Math(latex).mathFont(font).mathTypesettingStyle(.text))
        renderer.scale = scale
        guard let image = renderer.cgImage else { return nil }
        return Text(Image(image, scale: scale, label: Text(verbatim: latex)).renderingMode(.template))
            .baselineOffset(-bounds.descent)
    }
}

/// Format only explicit markers in prose after math is protected.
/// Constructing the runs from literal strings
/// keeps link, image and remote attachment attributes out of the result.
private enum WatchReplyProse {
    static func style(_ raw: String) -> AttributedString {
        // A very long or marker-heavy reply keeps all its text and equations.
        // Bound both the scan and the number of font changes on the wrist.
        guard raw.utf8.count <= 32_768 else { return AttributedString(ReplySanitizer.linkCollapsed(raw)) }
        var budget = 512
        for c in raw where c.isNewline || c == "*" || c == "`" {
            budget -= 1
            if budget < 0 { return AttributedString(ReplySanitizer.linkCollapsed(raw)) }
        }

        let text = linkLabels(in: raw)
        var output = AttributedString()
        var fence: (marker: Character, width: Int)?
        var start = text.startIndex
        while start < text.endIndex {
            let line = text[start...].prefix { !$0.isNewline }
            start = line.endIndex
            defer {
                if start < text.endIndex {
                    output.append(AttributedString(String(text[start])))
                    start = text.index(after: start)
                }
            }
            let trimmed = line.drop(while: { $0 == " " })
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let run = trimmed.prefix { $0 == marker }
                if run.count >= 3 {
                    if let open = fence {
                        if open.marker == marker, run.count >= open.width,
                           trimmed[run.endIndex...].allSatisfy(\.isWhitespace) {
                            fence = nil
                        }
                    } else {
                        fence = (marker, run.count)
                    }
                    output.append(literal(line, code: true))
                    continue
                }
            }
            if fence != nil || line.hasPrefix("    ") || line.hasPrefix("\t") {
                output.append(literal(line, code: true))
                continue
            }

            var body = line
            var heading = false
            let hashes = trimmed.prefix { $0 == "#" }
            if (1...6).contains(hashes.count), trimmed[hashes.endIndex...].first?.isWhitespace == true {
                body = trimmed[hashes.endIndex...].dropFirst()
                heading = true
            } else if let marker = trimmed.first, "-*+".contains(marker),
                      trimmed.dropFirst().first?.isWhitespace == true {
                output.append(AttributedString(String(line[..<trimmed.startIndex]) + "•"))
                body = trimmed.dropFirst()
            }
            // Numbered steps already have their label. Keep the actual numbers.
            output.append(inline(body, heading: heading))
        }
        return output
    }

    /// Protect brackets in inline code from the existing linear link scanner.
    /// Still collapse the entire reply together: a label can itself contain
    /// code. Only use stand-ins when neither scalar occurs in the source.
    private static func linkLabels(in text: String) -> String {
        guard text.contains("`"), text.contains("["),
              !text.unicodeScalars.contains("\u{E000}"), !text.unicodeScalars.contains("\u{E001}") else {
            return ReplySanitizer.linkCollapsed(text)
        }
        var protected = ""
        var start = text.startIndex
        while let open = text[start...].firstIndex(of: "`") {
            let ticks = text[open...].prefix { $0 == "`" }
            let width = ticks.count
            var end = ticks.endIndex
            while end < text.endIndex {
                if width < 3, text[end].isNewline { break }
                if text[end] == "`" {
                    let run = text[end...].prefix { $0 == "`" }
                    end = run.endIndex
                    if run.count == width {
                        protected += text[start..<open]
                        protected += text[open..<end].replacingOccurrences(of: "[", with: "\u{E000}")
                            .replacingOccurrences(of: "]", with: "\u{E001}")
                        start = end
                        break
                    }
                } else {
                    end = text.index(after: end)
                }
            }
            protected += text[start..<end]
            start = end
        }
        protected += text[start...]
        return ReplySanitizer.linkCollapsed(protected)
            .replacingOccurrences(of: "\u{E000}", with: "[")
            .replacingOccurrences(of: "\u{E001}", with: "]")
    }

    private static func literal(
        _ source: Substring, heading: Bool = false, bold: Bool = false, code: Bool = false
    ) -> AttributedString {
        var result = AttributedString(String(source))
        guard heading || bold || code else { return result }
        let font = Font.system(heading ? .footnote : .caption, design: code ? .monospaced : .default)
        result.font = heading || bold ? font.bold() : font
        return result
    }

    /// Pair delimiters in one forward pass. Only double stars toggle weight.
    /// Underscores, escaped punctuation and unmatched markers stay literal.
    private static func inline(_ line: Substring, heading: Bool) -> AttributedString {
        enum Mark { case star, bold, code(Substring) }
        var marks: [(range: Range<String.Index>, mark: Mark)] = []
        var openBold: Int?
        var i = line.startIndex
        while i < line.endIndex {
            let c = line[i]
            let start = i
            i = line.index(after: i)
            if c == "\\", i < line.endIndex {
                i = line.index(after: i)
            } else if c == "`" {
                let ticks = line[start...].prefix { $0 == "`" }
                let width = ticks.count
                i = ticks.endIndex
                while let close = line[i...].firstIndex(of: "`") {
                    let run = line[close...].prefix { $0 == "`" }
                    i = run.endIndex
                    if run.count == width {
                        marks.append((start..<i, .code(line[ticks.endIndex..<close])))
                        break
                    }
                }
                // An unmatched opener must never cause another suffix scan.
                if marks.last?.range.lowerBound != start { break }
            } else if c == "*" {
                let run = line[start...].prefix { $0 == "*" }
                i = run.endIndex
                guard run.count == 2 else { continue }
                if let opening = openBold, line[..<start].last?.isWhitespace == false {
                    marks[opening].mark = .bold
                    marks.append((start..<i, .bold))
                    openBold = nil
                } else if openBold == nil, line[i...].first?.isWhitespace == false {
                    openBold = marks.count
                    marks.append((start..<i, .star))
                }
            }
        }

        var output = AttributedString()
        var bold = false
        i = line.startIndex
        for (range, mark) in marks {
            output.append(literal(line[i..<range.lowerBound], heading: heading, bold: bold))
            switch mark {
            case .star: output.append(literal(line[range], heading: heading))
            case .bold: bold.toggle()
            case .code(let source): output.append(literal(source, heading: heading, bold: bold, code: true))
            }
            i = range.upperBound
        }
        output.append(literal(line[i...], heading: heading, bold: bold))
        return output
    }
}

/// A chain of equalities is easier to read as successive steps than as a
/// moving strip. Only break between complete, independently valid terms.
/// An unsplittable expression, such as a wide fraction, remains pannable.
private struct WatchDisplayEquation: View {
    let latex: String
    let fontSize: CGFloat
    @State private var availableWidth: CGFloat = 120

    var body: some View {
        let font = Math.Font(name: .latinModern, size: fontSize)
        let lines = wrappedEqualities(font: font)
        VStack(alignment: .leading, spacing: 5) {
            ForEach(lines.indices, id: \.self) { i in
                let equation = Math(lines[i]).mathFont(font).fixedSize()
                    .accessibilityLabel(Text(verbatim: lines[i]))
                ViewThatFits(in: .horizontal) {
                    equation
                    ScrollView(.horizontal) { equation }
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                }
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) {
            if $0 > 0 { availableWidth = $0 }
        }
    }

    private func wrappedEqualities(font: Math.Font) -> [String] {
        func fits(_ expression: String) -> Bool {
            Math.typographicBounds(for: expression, fitting: .unspecified, font: font, style: .display)
                .width <= availableWidth
        }
        guard !fits(latex), latex.contains("="),
              !["<=", ">=", "!=", ":=", "==", "=>", #"\="#].contains(where: latex.contains),
              !latex.contains(#"\begin"#) else { return [latex] }
        let terms = latex.split(separator: "=", omittingEmptySubsequences: false)
        guard terms.count <= 12, terms.allSatisfy({ !$0.isEmpty }) else { return [latex] }
        let parser = ReplyMathParser(plainText: true)
        var result: [String] = []
        var line = String(terms[0])
        for term in terms.dropFirst() {
            let segment = "=" + String(term)
            let joined = line + segment
            // A split inside a group or command must never reach the typesetter.
            guard parser.attributedString(for: "$$\(line)$$").textual.attachment != nil,
                  parser.attributedString(for: "$$\(segment)$$").textual.attachment != nil else {
                return [latex]
            }
            if fits(joined) {
                line = joined
            } else {
                result.append(line)
                line = segment
            }
        }
        return result + [line]
    }
}
