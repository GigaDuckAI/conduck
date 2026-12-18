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
}
