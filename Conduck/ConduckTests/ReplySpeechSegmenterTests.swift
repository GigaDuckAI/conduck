// SPDX-License-Identifier: Apache-2.0

// Exercise actual local sentence recognition, not a split-on-period stub.
// Speech must preserve content even when the network splits every character.
import XCTest
@testable import Conduck

@MainActor
final class ReplySpeechSegmenterTests: XCTestCase {
    func testRealBoundariesAcrossLanguagesAndArbitraryDelivery() throws {
        for (first, rest) in [
            ("Dr. Müller zahlt 3.14 €.", " Nächster Punkt."),
            ("確認しました。", "「次はOK。」完了。"),
            ("النتيجة v2.0 جاهزة.", " تم."),
            ("¡Vamos a la estación!", " El tren sale pronto."),
            ("Цена 3.14 рубля.", " Сегодня."),
            ("今天天气很好。", "我们出去吧！")
        ] {
            let input = first + rest
            for pieces in [[input], input.map { String($0) }] {
                var sut = ReplySpeechSegmenter()
                var chunks: [String] = []
                for piece in pieces { chunks += sut.append(piece) }
                XCTAssertEqual(chunks.first, first)
                chunks += try sut.finish(input)
                XCTAssertEqual(chunks.joined().filter { !$0.isWhitespace }, input.filter { !$0.isWhitespace })
                XCTAssertEqual(try sut.finish(input), [])
                XCTAssertEqual(sut.append("Stale tail."), [])
            }
        }
    }

    func testShortGreetingsWaitForLanguageContext() throws {
        var sut = ReplySpeechSegmenter()
        XCTAssertTrue(sut.append("Bonjour. Les").isEmpty)
        let more = " oiseaux aiment ce jardin. Ils"
        XCTAssertEqual(sut.append(more), ["Bonjour. Les oiseaux aiment ce jardin."])
        XCTAssertEqual(try sut.finish("Bonjour. Les" + more + " chantent."), ["Ils chantent."])
    }

    func testLengthLimitedReplyNeverSpeaksAnUnclosedFenceOrFormula() throws {
        for open in ["```python\n", "~~~swift\n", #"\["#, #"\("#, "$$"] {
            var sut = ReplySpeechSegmenter()
            let text = "The sky is blue.\n" + open + #"\frac{secret}{2}"#
            let early = sut.append(text)
            let spoken = try (early + sut.finish(text)).joined()
            XCTAssertTrue(spoken.contains("The sky is blue."))
            XCTAssertFalse(spoken.contains("secret"))
            XCTAssertFalse(spoken.contains("frac"))
        }
    }

    func testMarkupSpanningEventsAndNumericFraction() throws {
        let input = "Here is **one** simple fact. Read [this](https://example.com/a_(b))\n```py\nx=1. Another.\n```\nUse $a^2$ or " + #"\(\frac{1}{2}\)."#
        var sut = ReplySpeechSegmenter()
        let early = input.flatMap { sut.append(String($0)) }
        XCTAssertEqual(early, ["Here is one simple fact."])
        let tail = try sut.finish(input).joined()
        XCTAssertTrue(tail.contains("Read this"))
        XCTAssertTrue(tail.contains("1/2"))
        for raw in ["**", "https:", "example.com", "x=1", "a^2", #"\frac"#, "Here is one"] {
            XCTAssertFalse(tail.contains(raw), raw)
        }
    }

    func testUnspokenTailDoesNotExposeURLOrMathCommands() throws {
        let input = #"Используем формулу: \[ \frac1{d_1}+\frac1{d_2}=\frac1{54}. \] Ответ: 90 см. [ссылка](https://example.com/hidden"#
        var sut = ReplySpeechSegmenter()
        let result = (sut.append(input) + (try sut.finish(input))).joined()
        XCTAssertTrue(result.contains("Ответ"))
        XCTAssertFalse(result.contains("frac"))
        XCTAssertFalse(result.contains("hidden"))
        XCTAssertEqual(ReplySanitizer.spoken("It costs $5 and $10."), "It costs $5 and $10.")
    }

    func testFinishCatchesMissedDeltasAndRejectsChangedPrefix() throws {
        var sut = ReplySpeechSegmenter()
        XCTAssertEqual(sut.append("This is finished. More"), ["This is finished."])
        XCTAssertEqual(try sut.finish("This is finished. More has arrived."), ["More has arrived."])
        var changed = ReplySpeechSegmenter()
        XCTAssertEqual(changed.append("The answer is yes. Next"), ["The answer is yes."])
        XCTAssertThrowsError(try changed.finish("The answer is no. Next."))
        XCTAssertTrue(changed.append("Late. More").isEmpty)
    }

    func testBoundedVoiceRequestsAndNoLossAcrossOversizedDelta() throws {
        let text = String(repeating: "This is a fairly long sentence about birds. ", count: 300)
        for parts in [[text], text.components(separatedBy: " ").dropLast().map { $0 + " " }] {
            var sut = ReplySpeechSegmenter()
            var output = parts.flatMap { sut.append($0) }
            output += try sut.finish(text)
            XCTAssertLessThanOrEqual(output.count, SpeechSegmentationPolicy.standard.maxChunks)
            XCTAssertEqual(output.joined(separator: " ").split(separator: " "), text.split(separator: " "))
        }
    }
}
