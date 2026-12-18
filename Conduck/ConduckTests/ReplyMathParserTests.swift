// SPDX-License-Identifier: Apache-2.0

// Exercise the real Markdown and plaintext projections, including Textual's
// bounded attachment factory. A missing formula is worse than a literal one.

import Foundation
import Textual
import XCTest
@testable import Conduck

@MainActor
final class ReplyMathParserTests: XCTestCase {
    private func equations(_ result: AttributedString) -> [String] {
        result.runs.compactMap { $0.textual.attachment?.description }
    }

    func testLensExampleWithCompactFractionsSubscriptsAndCyrillicUnits() throws {
        let reply = #"Решение \[ \frac1{d_1}+\frac1{d_2}=\frac1{54}. \] Если \(d_1\) и \(d_2\), то \[d_1=90\text{ см}.\]"#
        for watch in [false, true] {
            let result = ReplyMathParser(plainText: watch).attributedString(for: reply)
            XCTAssertEqual(equations(result), [
                #"$$\frac1{d_1}+\frac1{d_2}=\frac1{54}.$$"#, "$d_1$", "$d_2$", #"$$d_1=90\text{ см}.$$"#
            ])
            XCTAssertTrue(String(result.characters).contains("Решение"))
        }
    }

    func testMarkdownCannotConsumeFormulaPunctuationOrBreakNormalFormatting() {
        let input = #"**Result** $a^{*}b^{*}$ and $$\left\{x_1\right\}$$ plus [help](https://example.org)."#
        let result = ReplyMathParser().attributedString(for: input)
        XCTAssertEqual(equations(result), [#"$a^{*}b^{*}$"#, #"$$\left\{x_1\right\}$$"#])
        XCTAssertTrue(result.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertEqual(result.runs.compactMap { $0.link?.absoluteString }, ["https://example.org"])
        let wrist = ReplyMathParser(plainText: true).attributedString(for: input)
        XCTAssertTrue(String(wrist.characters).hasSuffix("plus help."))
        XCTAssertFalse(wrist.runs.contains { $0.link != nil || $0.imageURL != nil })
    }

    func testBareDisplayRequiresStrongMathAndRespectsLinks() {
        let input = #"[ \frac1{d_1}=\frac1{90} ] [ d_1=90\text{ см}. ] [ordinary] (d_1) [\frac12](https://example.org/$abc$)"#
        let result = ReplyMathParser().attributedString(for: input)
        XCTAssertEqual(equations(result), [#"$$\frac1{d_1}=\frac1{90}$$"#, #"$$d_1=90\text{ см}.$$"#])
        XCTAssertTrue(String(result.characters).contains("[ordinary] (d_1)"))
        XCTAssertEqual(result.runs.compactMap { $0.link?.absoluteString }, ["https://example.org/$abc$"])
    }

    func testCodePricesEscapedDollarsAndUnfinishedDelimitersStayProse() {
        let input = #"""
        From $5 to $10, \$20 and \$30. `$code$` and `` \(x\) ``.
        ```swift
        print("$variable$")
        ```
        ~~~text
        \[a_1\]
        ~~~
        $still_open
        \[ not closed
        """#
        for watch in [false, true] {
            let result = ReplyMathParser(plainText: watch).attributedString(for: input)
            XCTAssertTrue(equations(result).isEmpty)
            XCTAssertTrue(String(result.characters).contains("$variable$"))
            XCTAssertTrue(String(result.characters).contains("$5 to $10"))
        }
    }

    func testMixedDollarMathFencesAndMultilineEquations() {
        let input = #"""
        Prices $5 and $20 are fine. $2x+1$.
        ```math
        \sqrt{x^2+y^2}
        ```
        $$
        \frac{1}{2}
        $$
        """#
        for watch in [false, true] {
            let result = ReplyMathParser(plainText: watch).attributedString(for: input)
            XCTAssertEqual(equations(result), ["$2x+1$", #"$$\sqrt{x^2+y^2}$$"#, #"$$\frac{1}{2}$$"#])
        }
    }

    func testMalformedUnsupportedAndUnboundedInputFallsBackToLiteralSource() {
        let invalid = [
            #"\frac"#, #"\frac{1}"#, #"\frac{1}{}"#, "x^{ }", #"\sqrt"#, #"\cfrac["#, #"x^{2"#, "x^", "(x", "x]",
            #"\unknowncommand{x}"#, "x≤y", String(repeating: "^", count: 4096),
            String(repeating: #"\sqrt"#, count: 600) + "x",
            String(repeating: "{", count: 300) + "x" + String(repeating: "}", count: 300),
            String(repeating: "x", count: 4097)
        ]
        for body in invalid {
            let source = "\\[\(body)\\]"
            let result = ReplyMathParser().attributedString(for: source)
            XCTAssertTrue(equations(result).isEmpty)
            XCTAssertEqual(String(result.characters), source)
        }
    }

    func testWristFallbackKeepsOnlyLinkLabelsInsideUnrecognizedFormulas() {
        let result = ReplyMathParser(plainText: true).attributedString(
            for: #"\[\unknown{[report](/private/files/report.pdf)}\]"#
        )
        XCTAssertEqual(String(result.characters), #"\[\unknown{report}\]"#)
    }

    func testWristDoesNotTreatGroupingOrARootIndexAsALink() {
        let source = #"$$[a+b](x+y)$$ and $$\sqrt[3](x)$$ [report](/private/files/report.pdf)"#
        let result = ReplyMathParser(plainText: true).attributedString(for: source)
        XCTAssertEqual(equations(result), ["$$[a+b](x+y)$$", #"$$\sqrt[3](x)$$"#])
        XCTAssertTrue(String(result.characters).hasSuffix("report"))
        XCTAssertFalse(String(result.characters).contains("/private"))
    }

    func testAdjacentEqualExpressionsRemainSeparateAndQuotedFencesCannotBypassValidation() {
        let input = "\\(x\\)\\(x\\)\n\n> ```math\n> \\cfrac[\n> ```"
        let result = ReplyMathParser().attributedString(for: input)
        XCTAssertEqual(equations(result), ["$x$", "$x$"])
        XCTAssertTrue(String(result.characters).contains(#"\cfrac["#))
        for run in result.runs {
            if case .codeBlock(let language) = run.presentationIntent?.components.first?.kind {
                XCTAssertNil(language)
            }
        }
    }
}
