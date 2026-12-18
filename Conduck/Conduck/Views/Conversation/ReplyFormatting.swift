// SPDX-License-Identifier: Apache-2.0

// Shared chat and Mac quick-reply typography. Code stays in Textual's native
// highlighting and selection pipeline. A button inside its selection overlay
// cannot reliably receive taps, so each code header publishes the button's
// bounds and the reply places the actual control ABOVE that overlay.

import SwiftUI
import Textual

/// Keep the exact code from the same parse that produced the visible blocks.
/// Textual's pasteboard formatter also reconstructs parent lists and quotes,
/// which can put bullets or additional indentation into a copied snippet.
@MainActor
final class ReplyMarkdownParser: MarkupParser {
    private var source = ""
    private var snippets: [(language: String?, text: String)] = []

    func attributedString(for input: String) -> AttributedString {
        let document = ReplyMathParser().attributedString(for: input)
        source = input
        snippets = document.runs[\.presentationIntent].compactMap { intent, range in
            guard case .codeBlock(let language) = intent?.components.first?.kind else { return nil }
            var body = String(document[range].characters)
            // Match Textual's CodeBlock.init. Drop only the line ending before
            // the closing fence. Leading spaces, tabs and empty lines matter.
            if body.last == "\n" { body.removeLast() }
            return (language, body)
        }
        return document
    }

    /// The rendered header preferences and the parser both use document order.
    /// Never let a tap during a popover reply change copy a different block.
    func code(at index: Int, in input: String, matching hints: [String?]) -> String? {
        guard input == source, snippets.indices.contains(index),
              snippets.map(\.language) == hints else { return nil }
        let body = snippets[index].text
        return body.contains(where: { !$0.isWhitespace }) ? body : nil
    }

    /// A fence hint is arbitrary agent output. Don't render metadata, paths,
    /// control characters or a second line in the space reserved for a language.
    static func languageName(_ hint: String?) -> String? {
        guard let token = hint?.split(maxSplits: 1, whereSeparator: \.isWhitespace).first,
              token.utf8.count <= 32,
              token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+#._-".contains($0)) })
        else { return nil }
        return String(token)
    }
}

private struct ReplyHeadingStyle: StructuredText.HeadingStyle {
    func makeBody(configuration: Configuration) -> some View {
        let scale: CGFloat = switch configuration.headingLevel {
        case 1: 1.35
        case 2: 1.2
        case 3: 1.1
        default: 1
        }
        configuration.label
            .textual.fontScale(scale)
            .textual.lineSpacing(.fontScaled(0.15))
            .textual.blockSpacing(.fontScaled(top: 1, bottom: 0.4))
            .fontWeight(.semibold)
            .foregroundStyle(AppColors.textEmphasis)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct CodeHeaderLocation {
    let bounds: Anchor<CGRect>
    let language: String?
}

private struct CodeHeaderLocations: PreferenceKey {
    static let defaultValue: [CodeHeaderLocation] = []
    static func reduce(value: inout [CodeHeaderLocation], nextValue: () -> [CodeHeaderLocation]) {
        value.append(contentsOf: nextValue())
    }
}

private struct ReplyCodeStyle: StructuredText.CodeBlockStyle {
    #if os(macOS)
    private let buttonSize: CGFloat = 30
    #else
    private let buttonSize: CGFloat = 44
    #endif

    func makeBody(configuration: Configuration) -> some View {
        let language = ReplyMarkdownParser.languageName(configuration.languageHint)
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(verbatim: language ?? String(
                    localized: "bubble.code.languageFallback", defaultValue: "Code",
                    bundle: AppLocalization.bundle, locale: AppLocalization.locale
                ))
                .font(.caption.monospaced().weight(.medium))
                .foregroundStyle(AppColors.textSecondary)
                .lineLimit(1)
                .padding(.leading, 12)

                Spacer(minLength: 0)
                Color.clear
                    .frame(width: buttonSize, height: buttonSize)
                    .anchorPreference(key: CodeHeaderLocations.self, value: .bounds) {
                        [CodeHeaderLocation(bounds: $0, language: configuration.languageHint)]
                    }
            }
            .background(AppColors.backgroundSecondary)
            // Keep the decorative language out of drag-selection and export.
            .transformPreference(Text.LayoutKey.self) { $0 = [] }

            Overflow {
                configuration.label
                    .textual.lineSpacing(.fontScaled(0.32))
                    .textual.fontScale(0.9)
                    .fixedSize(horizontal: false, vertical: true)
                    .monospaced()
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
            }
        }
        .background(AppColors.background)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(AppColors.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .textual.blockSpacing(.fontScaled(top: 0.88, bottom: 0))
    }
}

extension View {
    func replyFormatting(parser: ReplyMarkdownParser, source: String, messageID: UUID) -> some View {
        self
            .textual.headingStyle(ReplyHeadingStyle())
            .textual.unorderedListMarker(.hierarchical(.disc, .circle, .square))
            // At the default 1.5× cap even short words break across lines in
            // a six-column phone table. Let the grid take its natural width
            // up to a bounded overflow, leaving prose at the bubble width.
            .textual.tableStyle(.overflow(relativeWidth: 2.5))
            .textual.codeBlockStyle(ReplyCodeStyle())
            .overlayPreferenceValue(CodeHeaderLocations.self) { locations in
                if !locations.isEmpty {
                    GeometryReader { proxy in
                        ForEach(locations.indices, id: \.self) { index in
                            let rect = proxy[locations[index].bounds]
                            CopyReplyCodeButton {
                                parser.code(at: index, in: source, matching: locations.map(\.language))
                            }
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                        }
                    }
                    .id(messageID)
                }
            }
    }
}

private struct CopyReplyCodeButton: View {
    let code: () -> String?
    @State private var confirmation: UUID?

    var body: some View {
        let copied = String(localized: "bubble.copy.copied", defaultValue: "Copied",
                            bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        let copy = String(localized: "bubble.code.copy", defaultValue: "Copy code",
                          bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        MessageActionButton(
            systemImage: confirmation == nil ? "doc.on.doc" : "checkmark",
            size: 15,
            tint: confirmation == nil ? AppColors.textSecondary : AppColors.brandAmber,
            accessibilityLabel: Text(verbatim: confirmation == nil ? copy : copied)
        ) {
            guard let snippet = code() else { return }
            Pasteboard.copy(snippet)
            confirmation = UUID()
            AccessibilityAnnouncer.announce(copied)
        }
        .help(Text(verbatim: copy))
        .accessibilityIdentifier("bubble.copyCode")
        .task(id: confirmation) {
            guard confirmation != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            confirmation = nil
        }
    }
}
