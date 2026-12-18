// SPDX-License-Identifier: Apache-2.0

// Exercise the real wrist layout, including the bundled math fonts. An
// equation that parses but renders blank should fail the raster comparison.

import ImageIO
import SwiftUI
import XCTest
@testable import ConduckWatch_Watch_App

@MainActor
final class WatchReplyMathTests: XCTestCase {
    private func render(_ source: String, named name: String? = nil) throws -> Data {
        let renderer = ImageRenderer(content:
            WatchReplyText(text: source)
                .frame(width: 132, alignment: .leading)
                .padding(8)
                .background(Color.black)
                .environment(\.colorScheme, .dark)
        )
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 296)
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        if let name {
            let attachment = XCTAttachment(data: png as Data, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        return png as Data
    }

    func testWristShowsFractionsAndInlineSubscripts() throws {
        let equation = #"\[ \frac1{d_1}+\frac1{d_2}=\frac1{54}. \]"#
        let reply = #"Для линзы \(d_1\) и \(d_2\) связаны."# + "\n" + equation + "\n" + #"Ответ: \(d_1=90\text{ см}\)."#
        _ = try render(reply, named: "Watch lens equation")
        XCTAssertNotEqual(try render(equation), try render(#"\[ \frac{2}{3} \]"#))
        XCTAssertNotEqual(try render(#"Length \(d_1\)"#), try render(#"Length \(d_2\)"#))
    }

    func testWideDisplayMathLeavesSurroundingProseInTheBubble() throws {
        let wide = #"\[ \frac1{d_1}=\frac1{54}-\frac1{135}=\frac{5-2}{270}=\frac1{90} \]"#
        let source = "First line\n\(wide)\nLast line"
        let rows = WatchReplyText(text: source).rows()
        XCTAssertEqual(rows.count, 3)
        guard rows.count == 3, case let .equation(latex) = rows[1] else {
            return XCTFail("The formula needs an independent row")
        }
        XCTAssertEqual(latex, String(wide.dropFirst(3).dropLast(3)))
        let result = try render(source, named: "Watch wide equation")
        XCTAssertNotEqual(result, try render("First line\n\\[1+2=3\\]\nLast line"))
    }

    func testInlineEquationsKeepLineBreaks() throws {
        XCTAssertNotEqual(try render("Step 1\n\\(x\\)\nStep 2"), try render("Step 1\\(x\\)Step 2"))
    }

    func testWristStylesHeadingsListsAndBoldAcrossAnInlineEquation() throws {
        let source = #"""
        ## Решение

        - **Ответ: \(d_1=90\text{ см}\).**
        * See [notes](/private/home/notes.md)
        3. Use `d_1`.
        """#
        let output = WatchReplyText.document(for: source)
        XCTAssertEqual(String(output.characters), "Решение\n\n• Ответ: \u{FFFC}.\n• See notes\n3. Use d_1.")
        XCTAssertFalse(output.runs.contains { $0.link != nil || $0.imageURL != nil })
        let heading = try XCTUnwrap(output.runs.first)
        XCTAssertEqual(heading.font, Font.system(.footnote, design: .default).bold())
        let answer = try XCTUnwrap(output.runs.first { String(output[$0.range].characters).contains("Ответ") })
        XCTAssertEqual(answer.font, Font.system(.caption, design: .default).bold())
        let code = try XCTUnwrap(output.runs.first { String(output[$0.range].characters) == "d_1" })
        XCTAssertEqual(code.font, Font.system(.caption, design: .monospaced))
        _ = try render(source, named: "Watch formatted reply")
    }

    func testCodeFencesIdentifiersAndUnrecognizedMathRemainLiteral() {
        let source = #"""
        file_name_1 and **unfinished
        ``a_`b` **keep**``
        ```swift
        # Header
        - **literal** $x$
        ```
        \[\unknown{**unchanged**}\]
        """#
        let output = WatchReplyText.document(for: source)
        XCTAssertEqual(String(output.characters), source.replacingOccurrences(
            of: "``a_`b` **keep**``", with: "a_`b` **keep**"))
    }

    func testHeavyFormattingFallsBackToSanitizedTextWithEquationsIntact() {
        let body = String(repeating: "**heavy** ", count: 300)
        let source = body + #"[file](/private/file.txt) \(x\)"#
        XCTAssertEqual(String(WatchReplyText.document(for: source).characters), body + "file \u{FFFC}")
    }

    func testCodeKeepsCallSyntaxAndLinkLabelsCanContainCode() {
        let source = #"`array[i](x)` and [`read_me[1]`](/private/hidden) plus `$x$ **bold**`"#
        let output = WatchReplyText.document(for: source)
        XCTAssertEqual(String(output.characters), "array[i](x) and read_me[1] plus $x$ **bold**")
        XCTAssertFalse(output.runs.contains { $0.link != nil || $0.imageURL != nil })
    }
}
