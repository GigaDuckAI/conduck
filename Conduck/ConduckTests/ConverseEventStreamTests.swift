// SPDX-License-Identifier: Apache-2.0

// Exercise the transport-independent boundary with arbitrary callback splits.
// The final envelope must satisfy both shipped decoders. In particular a
// successful HTTP exchange does not imply a complete answer.

import XCTest
@testable import Conduck

final class ConverseEventStreamTests: XCTestCase {
    private let hello = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hello\"}}]}\n\n"
    private let stop = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
    private let done = "data: [DONE]\n\n"

    func testOnlySuccessfulEventStreamsUseThisParser() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/"))
        for (status, type, accepted) in [
            (200, "text/event-stream; charset=utf-8", true),
            (200, "application/json", false),
            (401, "text/event-stream", false),
            (503, "text/event-stream", false)
        ] {
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": type]))
            XCTAssertEqual(ConverseEventStream.accepts(response), accepted)
        }
    }

    func testSingleByteDeliveryPreservesUTF8AndEmitsOnlyNewChoiceZeroText() throws {
        let wire = """
        \u{FEFF}: keep-alive
        id: 12
        retry: 3000

        data: {"id":"r","model":"m","choices":[{"index":0,"delta":{"role":"assistant","content":null}}]}

        event: hermes.tool.progress
        data: {"choices":[{"index":0,"delta":{"content":"tool trace"}}]}

        data: {"choices":[{"index":0,"delta":{"reasoning_content":"private","tool_calls":[{"id":"private"}]}}]}

        data: {"choices":[{"index":1,"delta":{"content":"alternate"}},
        data: {"index":0,"delta":{"content":"Привет 🌎"}}]}

        data:{"choices":[{"index":0,"delta":{"content":"!  "},"finish_reason":"stop"}]}

        data: {"choices":[],"usage":{"prompt_tokens":12,"total_tokens":19,"completion_tokens":7,"prompt_tokens_details":{"cached_tokens":2,"cache_write_tokens":1},"completion_tokens_details":{"reasoning_tokens":3}}}

        data: [DONE]


        """.replacingOccurrences(of: "\n", with: "\r\n")
        var stream = ConverseEventStream()
        var fragments: [String] = []
        for byte in wire.utf8 {
            if let fragment = try stream.append(Data([byte])) { fragments.append(fragment) }
        }
        XCTAssertEqual(fragments, ["Привет 🌎", "!  "])
        let body = try stream.finish()
        XCTAssertEqual(try JSONDecoder().decode(ConverseResponse.self, from: body).firstReplyContent, "Привет 🌎!  ")
        XCTAssertEqual(GatewayResponseMetadata.parse(body), GatewayResponseMetadata(
            reportedModel: "m", reportedResponseID: "r", finishReason: "stop",
            reportedInputTokens: 12, reportedOutputTokens: 7, reportedTotalTokens: 19,
            reportedCachedInputTokens: 2, reportedCacheWriteInputTokens: 1, reportedReasoningOutputTokens: 3))
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("private"))
    }

    func testMultipleEventsPerCallbackAndNoOptionalMetadata() throws {
        var stream = ConverseEventStream()
        let second = "data: {\"choices\":[{\"delta\":{\"content\":\" again\"}}]}\r\r"
        XCTAssertEqual(try stream.append(Data((hello + second).utf8)), "Hello again")
        XCTAssertNil(try stream.append(Data("data: [DONE]".utf8)))
        let body = try stream.finish()
        XCTAssertEqual(try JSONDecoder().decode(ConverseResponse.self, from: body).firstReplyContent, "Hello again")
        XCTAssertTrue(GatewayResponseMetadata.parse(body).isEmpty)
    }

    /// Two OpenRouter providers emitted this terminal pair. Only the
    /// accounting frame has usage, and neither frame contributes text.
    func testOpenRouterRepeatsTheStopOnItsUsageFrame() throws {
        let content = #"data: {"id":"r","object":"chat.completion.chunk","model":"m","choices":[{"index":0,"delta":{"content":"Hello","role":"assistant"},"finish_reason":null}]}"#
        let terminal = #"{"index":0,"delta":{"content":"","role":"assistant"},"finish_reason":"stop","native_finish_reason":"completed"}"#
        let frame = #"data: {"id":"r","object":"chat.completion.chunk","model":"m","choices":[\#(terminal)]"#
        let usage = #","usage":{"prompt_tokens":18,"completion_tokens":6,"total_tokens":24,"completion_tokens_details":{"reasoning_tokens":0}}}"#
        let bytes = Data((content + "\n\n" + frame + "}\n\n" + frame + usage + "\n\n" + done).utf8)

        for width in [1, 257, bytes.count] {
            var stream = ConverseEventStream()
            var fragments: [String] = []
            for start in stride(from: 0, to: bytes.count, by: width) {
                let part = bytes[start..<min(start + width, bytes.count)]
                if let delta = try stream.append(part) { fragments.append(delta) }
            }
            XCTAssertEqual(fragments, ["Hello"])
            let body = try stream.finish()
            XCTAssertEqual(try JSONDecoder().decode(ConverseResponse.self, from: body).firstReplyContent, "Hello")
            XCTAssertEqual(GatewayResponseMetadata.parse(body), GatewayResponseMetadata(
                reportedModel: "m", reportedResponseID: "r", finishReason: "stop",
                reportedInputTokens: 18, reportedOutputTokens: 6, reportedTotalTokens: 24,
                reportedReasoningOutputTokens: 0))
        }
    }

    func testUnrelatedUsageDoesNotReplaceTheSavedReplyIdentityOrCounts() throws {
        let terminal = #"data: {"id":"r","model":"m","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"total_tokens":12}}"#
        for unrelated in [
            #"data: {"id":"other","model":"m","choices":[],"usage":{"total_tokens":999}}"#,
            #"data: {"id":"r","model":"other","usage":{"total_tokens":999}}"#
        ] {
            var stream = ConverseEventStream()
            let wire = hello + terminal + "\n\n" + unrelated + "\n\n" + done
            XCTAssertEqual(try stream.append(Data(wire.utf8)), "Hello")
            let metadata = GatewayResponseMetadata.parse(try stream.finish())
            XCTAssertEqual(metadata.reportedResponseID, "r")
            XCTAssertEqual(metadata.reportedModel, "m")
            XCTAssertEqual(metadata.reportedTotalTokens, 12)
        }
    }

    func testOnlyOneConsistentEmptyTerminalChoiceMayCarryUsage() throws {
        let prefix = hello + #"data: {"id":"r","model":"m","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"# + "\n\n"
        let footer = #"data: {"id":"r","model":"m","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":"stop"}],"usage":{"total_tokens":9}}"# + "\n\n"
        let invalid = [
            footer + footer,
            footer.replacingOccurrences(of: #""stop""#, with: #""length""#),
            footer.replacingOccurrences(of: #""r""#, with: #""different""#),
            footer.replacingOccurrences(of: #""m""#, with: #""different""#),
            footer.replacingOccurrences(of: #"{"total_tokens":9}"#, with: "null"),
            footer.replacingOccurrences(of: #""content":"""#, with: #""content":"late""#),
            footer.replacingOccurrences(of: #""content":"""#, with: #""content":0"#),
            footer.replacingOccurrences(of: #""assistant""#, with: #""tool""#),
            footer.replacingOccurrences(of: #""content":"""#, with: #""tool_calls":[]"#),
            footer.replacingOccurrences(of: #""content":"""#, with: #""reasoning":"trace""#),
            footer.replacingOccurrences(of: #""delta":"#, with: #""message":{"content":"late"},"delta":"#),
            footer.replacingOccurrences(of: #""delta":"#, with: #""error":{"message":"late"},"delta":"#)
        ]
        for wire in invalid {
            var stream = ConverseEventStream()
            XCTAssertEqual(try stream.append(Data(prefix.utf8)), "Hello")
            XCTAssertThrowsError(try stream.append(Data((wire + done).utf8)))
            XCTAssertThrowsError(try stream.finish())
        }
    }

    func testHermesStatusIsNeitherAnswerTextNorAMetadataSource() throws {
        var stream = ConverseEventStream()
        let status = "event: hermes.status\n" +
            #"data: {"kind":"warning","text":"Waiting for provider","usage":{"total_tokens":123}}"# + "\n\n"
        let final = #"data: {"choices":[{"index":0,"delta":{"content":" again."},"finish_reason":"stop"}]}"#
        XCTAssertEqual(try stream.append(Data(hello.utf8)), "Hello")
        XCTAssertNil(try stream.append(Data(status.utf8)))
        XCTAssertEqual(try stream.append(Data((final + "\n\n" + done).utf8)), " again.")
        let body = try stream.finish()
        XCTAssertEqual(try JSONDecoder().decode(ConverseResponse.self, from: body).firstReplyContent, "Hello again.")
        XCTAssertNil(GatewayResponseMetadata.parse(body).reportedTotalTokens)
    }

    func testLengthAndUsageAreObservedWithoutCoercingMalformedOptionalNumbers() throws {
        var stream = ConverseEventStream()
        let usage = """
        data: {"usage":{"prompt_tokens":12.0,"completion_tokens":true,"total_tokens":0},"model":"bad\\u202emodel"}


        """
        let wire = hello + stop.replacingOccurrences(of: "stop", with: "length") + usage + done
        XCTAssertEqual(try stream.append(Data(wire.utf8)), "Hello")
        let body = try stream.finish()
        XCTAssertEqual(GatewayResponseMetadata.parse(body),
                       GatewayResponseMetadata(finishReason: "length", reportedTotalTokens: 0))
    }

    func testTerminalChoiceCanEndAtCleanEOFWithFinalTextAndUsage() throws {
        let last = #"data: {"choices":[{"index":0,"delta":{"content":" мир! 👋"},"finish_reason":"stop"}]}"#
        let usage = #"data: {"choices":[],"usage":{"total_tokens":11}}"#
        for reason in ["stop", "length"] {
            let wire = hello + last.replacingOccurrences(of: "stop", with: reason)
                + "\r\n\r\n" + usage + "\r\n\r\n: keep-alive\r\n"
            var stream = ConverseEventStream()
            var preview = ""
            for byte in wire.utf8 {
                preview += try stream.append(Data([byte])) ?? ""
            }
            XCTAssertEqual(preview, "Hello мир! 👋")
            XCTAssertFalse(stream.receivedDone)
            XCTAssertFalse(stream.endedBeforeClose(URLError(.cancelled)))
            let body = try stream.finish()
            XCTAssertEqual(try JSONDecoder().decode(ConverseResponse.self, from: body).firstReplyContent, preview)
            XCTAssertEqual(GatewayResponseMetadata.parse(body),
                           GatewayResponseMetadata(finishReason: reason, reportedTotalTokens: 11))
        }
    }

    func testEOFNeverCommitsAnUnterminatedOrAmbiguousAnswer() throws {
        let text = #"data: {"id":"r","model":"m","choices":[{"delta":{"content":"Hi"}}]}"# + "\n\n"
        let other = #"data: {"id":"other","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
        let replacement = #"data: {"choices":[{"message":{"content":"Other"},"finish_reason":"stop"}]}"#
        let legacy = #"data: {"choices":[{"text":"remaining","finish_reason":"stop"}]}"#
        let tool = #"data: {"choices":[{"delta":{"tool_calls":[{"id":"call"}]}}]}"#
        let invalid: [String] = [
            hello, hello + String(stop.dropLast()), hello + String(stop.dropLast(2)), hello + stop + "data: [DO",
            hello + stop + "data:\n", hello + stop + "event: ping\n",
            hello + stop.replacingOccurrences(of: "0", with: "1"),
            text + other + "\n\n", text + replacement + "\n\n", text + legacy + "\n\n",
            text + tool + "\n\n" + stop,
            stop, stop + done, done
        ]
        for wire in invalid {
            var stream = ConverseEventStream()
            _ = try stream.append(Data(wire.utf8))
            XCTAssertThrowsError(try stream.finish())
        }
    }

    func testFramedStopCannotExcuseTransportFailureOrHideALateError() throws {
        var cut = ConverseEventStream()
        _ = try cut.append(Data((hello + stop).utf8))
        XCTAssertTrue(cut.interrupted(by: URLError(.networkConnectionLost)))
        XCTAssertThrowsError(try cut.finish(cleanEOF: false))

        var lateError = ConverseEventStream()
        _ = try lateError.append(Data((hello + stop).utf8))
        XCTAssertThrowsError(try lateError.append(Data("event: error\ndata: {}\n\n".utf8)))
        XCTAssertThrowsError(try lateError.finish())
    }

    func testProxyCanRepeatAnEmptyStopForTheSameReplyOnly() throws {
        let frame = #"data: {"id":"r","model":"m","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"# + "\n\n"
        var stream = ConverseEventStream()
        XCTAssertEqual(try stream.append(Data((hello + frame + frame + frame + done).utf8)), "Hello")
        XCTAssertEqual(try JSONDecoder().decode(ConverseResponse.self, from: stream.finish()).firstReplyContent, "Hello")
        for invalid in [
            stop, frame.replacingOccurrences(of: #""r""#, with: #""other""#),
            frame.replacingOccurrences(of: "stop", with: "length"),
            frame.replacingOccurrences(of: "{}", with: #"{"content":"more"}"#)
        ] {
            var bad = ConverseEventStream()
            XCTAssertThrowsError(try bad.append(Data((hello + frame + invalid + done).utf8)))
        }
        let text = #"data: {"id":"r","model":"m","choices":[{"delta":{"content":"Hi"}}]}"# + "\n\n"
        let foreign = frame.replacingOccurrences(of: #""r""#, with: #""other""#)
        var mixed = ConverseEventStream()
        XCTAssertThrowsError(try mixed.append(Data((text + foreign + frame + done).utf8)))
    }

    func testOnlyPostDoneConnectionTeardownCanBeIgnored() throws {
        var stream = ConverseEventStream()
        _ = try stream.append(Data(hello.utf8))
        let closes = [URLError(.networkConnectionLost), URLError(.timedOut), URLError(.cancelled)]
        for close in closes { XCTAssertFalse(stream.endedBeforeClose(close)) }
        _ = try stream.append(Data("data: [DONE]\n\n".utf8))
        for close in closes { XCTAssertTrue(stream.endedBeforeClose(close)) }
        XCTAssertFalse(stream.endedBeforeClose(URLError(.serverCertificateUntrusted)))
        XCTAssertNoThrow(try stream.finish())
    }

    func testInterruptionRequiresAValidDraftAndAnExplicitRetry() throws {
        var stream = ConverseEventStream()
        XCTAssertFalse(stream.interrupted(by: URLError(.timedOut)))
        _ = try stream.append(Data(hello.replacingOccurrences(of: "Hello", with: "  ").utf8))
        XCTAssertFalse(stream.interrupted(by: URLError(.networkConnectionLost)))
        _ = try stream.append(Data(hello.utf8))
        XCTAssertTrue(stream.interrupted(by: URLError(.networkConnectionLost)))
        XCTAssertTrue(stream.interrupted(by: URLError(.timedOut)))
        XCTAssertFalse(stream.interrupted(by: URLError(.cancelled)))
        XCTAssertFalse(stream.interrupted(by: URLError(.serverCertificateUntrusted)))
        XCTAssertThrowsError(try stream.finish()) { error in
            let failure = error as? AppError
            XCTAssertEqual(failure?.errorCode, AppError.remoteAgentStreamInterrupted.errorCode)
            XCTAssertEqual(failure?.isRetryable, true)
            XCTAssertEqual(failure?.maxAttempts, 1)
        }

        var broken = ConverseEventStream()
        _ = try broken.append(Data((hello + "data: {").utf8))
        XCTAssertThrowsError(try broken.finish()) { error in
            XCTAssertEqual((error as? AppError)?.errorCode, AppError.remoteAgentInvalidResponse.errorCode)
        }
    }

    func testErrorsRemainFatalAfterTheAnswerStartsEvenIfTheServerSendsDone() throws {
        for event in [
            "event: error\ndata: {}",
            #"data: {"error":{"message":"failure"}}"#,
            #"data: {"choices":[{"delta":{},"finish_reason":"error"}]}"#,
            #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            #"data: {"choices":[{"delta":{"content":42}}]}"#,
            #"data: {"choices":[{"delta":{"role":"tool","content":"unexpected"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"a"}},{"delta":{"content":"b"}}]}"#,
            #"data: {"choices":[{"index":false,"delta":{"content":"a"}}]}"#,
            "data: {"
        ] {
            var stream = ConverseEventStream()
            XCTAssertEqual(try stream.append(Data(hello.utf8)), "Hello")
            XCTAssertThrowsError(try stream.append(Data((event + "\n\n" + done).utf8)))
            XCTAssertThrowsError(try stream.finish())
        }
    }

    func testNoExtraTextAfterStopOrEventsAfterDone() throws {
        for terminal in [stop, done] {
            var stream = ConverseEventStream()
            _ = try stream.append(Data((hello + terminal).utf8))
            XCTAssertThrowsError(try stream.append(Data(hello.utf8)))
            XCTAssertThrowsError(try stream.finish())
        }
    }

    func testFramedDoneAllowsClosingWithoutWaitingForServerEOF() throws {
        var stream = ConverseEventStream()
        _ = try stream.append(Data((hello + stop + "data: [DONE]\n").utf8))
        XCTAssertFalse(stream.receivedDone)
        _ = try stream.append(Data("\n".utf8))
        XCTAssertTrue(stream.receivedDone)
        _ = try stream.finish()
    }

    func testNonUTF8JSONCannotMasqueradeAsAValidEvent() throws {
        var stream = ConverseEventStream()
        var bytes = Data("data: ".utf8)
        let json = #"{"choices":[{"delta":{"content":"unexpected"}}]}"#
        bytes.append(try XCTUnwrap(json.data(using: .utf16LittleEndian)))
        bytes.append(Data(("\n\n" + done).utf8))
        XCTAssertThrowsError(try stream.append(bytes))
        XCTAssertThrowsError(try stream.finish())
    }

    func testByteLimitAppliesAcrossCallbacksIncludingCommentBytes() throws {
        var stream = ConverseEventStream()
        _ = try stream.append(Data(": heartbeat\n\n".utf8))
        let tooMuch = Data(repeating: 32, count: Constants.maxBackgroundResponseBytes)
        XCTAssertThrowsError(try stream.append(tooMuch))
        XCTAssertThrowsError(try stream.finish())
    }
}
