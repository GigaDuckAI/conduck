// SPDX-License-Identifier: Apache-2.0

// Verify the exact text offered by each code header without writing to the
// user's clipboard. Resolve against the same Markdown document as the app.

import XCTest
import Textual
@testable import Conduck

@MainActor
final class ReplyFormattingTests: XCTestCase {
    func testLiveReplySealsCompletedMarkdownAndMathWithoutActivatingLinksOrImages() throws {
        let paragraph = #"**Lens** \(\frac1{d_1}\) [report](file:///private/report) ![pic](https://example.test/a)"#
        let open = #"\[\frac1{d_2}"#
        let preview = LiveReplySections(paragraph + "\n\n" + open)
        XCTAssertEqual(preview.closed, [paragraph])
        XCTAssertEqual(preview.tail, open)
        XCTAssertEqual(preview.standaloneEquation, "")
        let parsed = LiveReplyParser().attributedString(for: try XCTUnwrap(preview.closed.first))
        XCTAssertTrue(parsed.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertEqual(parsed.runs.compactMap { $0.textual.attachment?.description }, [#"$\frac1{d_1}$"#])
        XCTAssertTrue(String(parsed.characters).contains("report"))
        XCTAssertFalse(parsed.runs.contains { $0.link != nil || $0.imageURL != nil })

        let equation = open + #"\]"#
        XCTAssertEqual(LiveReplySections(equation).standaloneEquation, equation)
        XCTAssertNil(LiveReplySections(equation + " and more").standaloneEquation)
        let next = LiveReplySections(paragraph + "\n\n" + equation + "\n\nMore")
        XCTAssertEqual(next.closed, [paragraph, equation])
        XCTAssertEqual(next.tail, "More")
    }

    func testLiveReplyKeepsOpenBlocksIntactAcrossBlankLines() {
        for (start, end) in [
            ("````swift\nlet x = 1\n\n```\n", "````"),
            ("~~~\n$$\n\nstill code\n", "~~~"),
            ("$$\nx\n\n+y\n", "$$"),
            ("\\[\nx\n\n+y\n", "\\]")
        ] {
            let open = LiveReplySections(start)
            XCTAssertTrue(open.closed.isEmpty)
            XCTAssertEqual(open.tail, start)
            let sealed = LiveReplySections(start + end + "\n\nNext")
            XCTAssertEqual(sealed.closed, [start + end])
            XCTAssertEqual(sealed.tail, "Next")
        }
    }

    func testLiveReplyFallsBackToLiteralTailAtFormattingLimits() {
        let paragraph = "保留"
        let repeated = String(repeating: paragraph + "\r\n\r\n", count: LiveReplySections.blockLimit + 1)
        let preview = LiveReplySections(repeated)
        XCTAssertEqual(preview.closed, Array(repeating: paragraph, count: LiveReplySections.blockLimit))
        XCTAssertEqual(preview.tail, paragraph + "\r\n\r\n")
        let huge = String(repeating: "🐥", count: LiveReplySections.markupByteLimit) + "\n\nMore"
        let capped = LiveReplySections("Done\n\n" + huge)
        XCTAssertEqual(capped.closed, ["Done"])
        XCTAssertEqual(capped.tail, huge)
    }

    func testTwoBlocksWithSameLanguageCopyIndependentlyAndPreserveWhitespace() {
        let reply = """
        # Two examples

        ```python
        def value():
            return 1\u{20}\u{20}

        ```

        Ignore `inline code` and the equation \\(d_1\\).

        ```python
        print("100%")
        ```
        """
        let parser = ReplyMarkdownParser()
        let document = parser.attributedString(for: reply)
        let languages: [String?] = ["python", "python"]
        XCTAssertEqual(parser.code(at: 0, in: reply, matching: languages), "def value():\n    return 1  \n")
        XCTAssertEqual(parser.code(at: 1, in: reply, matching: languages), #"print("100%")"#)
        XCTAssertTrue(document.runs.contains { $0.textual.attachment != nil })
    }

    func testNestedSnippetHasNoListMarkerOrQuoteAndTreatsMathAsCode() {
        let reply = #"""
        1. Run this

           ```sh
           echo "$HOME"
           ```

        > ```
        > \[ x_1 = \frac{1}{2} \]
        > ```
        """#
        let parser = ReplyMarkdownParser()
        _ = parser.attributedString(for: reply)
        let languages: [String?] = ["sh", nil]
        XCTAssertEqual(parser.code(at: 0, in: reply, matching: languages), #"echo "$HOME""#)
        XCTAssertEqual(parser.code(at: 1, in: reply, matching: languages), #"\[ x_1 = \frac{1}{2} \]"#)
    }

    func testQuotedTildeFenceCopiesLiteralDollarsWhileProseStillTypesets() {
        let reply = "> ~~~txt\n> $x$\n> ~~~\n\nOutside: $y$"
        let parser = ReplyMarkdownParser()
        let document = parser.attributedString(for: reply)
        XCTAssertEqual(parser.code(at: 0, in: reply, matching: ["txt"]), "$x$")
        XCTAssertEqual(document.runs.compactMap { $0.textual.attachment?.description }, ["$y$"])
    }

    func testStalePopoverOrMismatchedHeadersCannotCopyAnotherReply() {
        let parser = ReplyMarkdownParser()
        let old = "```swift\nlet x = 1\n```"
        let next = "```swift\nlet x = 2\n```"
        _ = parser.attributedString(for: old)
        _ = parser.attributedString(for: next)
        XCTAssertNil(parser.code(at: 0, in: old, matching: ["swift"]))
        XCTAssertNil(parser.code(at: 0, in: next, matching: ["swift", "swift"]))
        XCTAssertNil(parser.code(at: 0, in: next, matching: ["python"]))
        XCTAssertNil(parser.code(at: 1, in: next, matching: ["swift"]))
        XCTAssertEqual(parser.code(at: 0, in: next, matching: ["swift"]), "let x = 2")
    }

    func testHeaderUsesOnlyABoundedLanguageName() {
        XCTAssertEqual(ReplyMarkdownParser.languageName("c++ linenums=1"), "c++")
        XCTAssertEqual(ReplyMarkdownParser.languageName("c#"), "c#")
        for hint in ["", "  ", "../secret", "x\u{202E}txt", "http://example.org", String(repeating: "a", count: 100)] {
            XCTAssertNil(ReplyMarkdownParser.languageName(hint))
        }
    }
}
