// SPDX-License-Identifier: Apache-2.0

// The wrist draws only local equations. Prose and link labels stay literal,
// with no Markdown image loader or link action. A wide equation gets its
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

    // Only the shared parser can produce a validated math attachment. Its
    // description includes the delimiters. Keep the text runs on either side
    // of an inline equation in a single wrapping SwiftUI Text.
    func rows() -> [Row] {
        let document = ReplyMathParser(plainText: true).attributedString(for: text)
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
        let runs = Array(document.runs)
        func isDisplay(_ index: Int) -> Bool {
            runs.indices.contains(index) && runs[index].textual.attachment?.description.hasPrefix("$$") == true
        }
        for (index, run) in runs.enumerated() {
            guard let source = run.textual.attachment?.description else {
                // The vertical stack supplies a break on either side of a
                // display equation. Preserve line breaks beside inline math.
                var part = String(document[run.range].characters)
                if isDisplay(index - 1), part.first?.isNewline == true { part.removeFirst() }
                if isDisplay(index + 1), part.last?.isNewline == true { part.removeLast() }
                if !part.isEmpty { append(Text(verbatim: part)) }
                continue
            }
            let display = source.hasPrefix("$$")
            let n = display ? 2 : 1
            let latex = String(source.dropFirst(n).dropLast(n))
            if !display, let inline = inlineMath(latex) {
                append(inline)
            } else {
                flush()
                rows.append(.equation(latex))
            }
        }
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
