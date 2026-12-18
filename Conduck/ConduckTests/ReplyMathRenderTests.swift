// SPDX-License-Identifier: Apache-2.0

// Inspect the same selectable reply view used by the conversation thread.
// Exercise the actual math fonts and leave a reviewable image in the result.

#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import Conduck

@MainActor
final class ReplyMathRenderTests: XCTestCase {
    private func render(_ source: String, named name: String? = nil) throws -> Data {
        // Textual installs the parsed runs on appearance and positions the
        // attachments after layout. A single ImageRenderer pass captures the
        // initial empty layout and cannot draw the text interaction overlay.
        let host = UIHostingController(rootView:
            AgentMarkdownBody(messageID: UUID(), text: source)
                .frame(width: 254, alignment: .leading)
                .padding(14)
                .background(Color(white: 0.13))
                .environment(\.colorScheme, .dark)
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let parent = try XCTUnwrap(window.rootViewController)
        parent.addChild(host)
        host.safeAreaRegions = []
        host.view.frame = CGRect(x: 0, y: 0, width: 282, height: 600)
        parent.view.addSubview(host.view)
        host.didMove(toParent: parent)
        for _ in 0..<3 {
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            let size = host.sizeThatFits(in: CGSize(width: 282, height: 4096))
            host.view.frame.size = CGSize(width: 282, height: ceil(size.height))
        }
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
        }
        XCTAssertEqual(image.size.width, 282)
        if let name {
            let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        return try XCTUnwrap(image.pngData())
    }

    func testLensReplyRendersInsideANarrowChatBubble() throws {
        let formula = #"\frac1{d_1}+\frac1{d_2}=\frac1{54}"#
        let reply = #"""
        **Решение**

        Используем формулу тонкой линзы: \[ \frac1{d_1}+\frac1{d_2}=\frac1{54}. \]

        Пусть \(d_2=135\) см. Тогда
        \[ \frac1{d_1}=\frac1{54}-\frac1{135}=\frac{5-2}{270}=\frac1{90}, \]
        значит, \[ d_1=90\text{ см}. \]

        **Ответ: 90 см.**
        """#
        _ = try render(reply, named: "Phone lens equation")
        let bracket = try render("\\[\(formula)\\]")
        XCTAssertEqual(bracket, try render("$$\(formula)$$"))
        XCTAssertNotEqual(bracket, try render("\\[x\\]"))
        XCTAssertNotEqual(try render(#"Length \(d_1\)"#), try render(#"Length \(d_2\)"#))
    }

    func testOversizedExpressionStaysVisibleWithoutExpensiveLayout() throws {
        let deep = String(repeating: #"\sqrt{"#, count: 100) + "x" + String(repeating: "}", count: 100)
        let start = Date()
        let fallback = try render("$$\(deep)$$")
        XCTAssertNotEqual(fallback, try render("$$x$$"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}
#endif
