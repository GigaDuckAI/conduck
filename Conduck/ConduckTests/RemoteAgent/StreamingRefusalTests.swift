// SPDX-License-Identifier: Apache-2.0

// An explicit stream refusal exposes a different retry action. Avoid
// offering it for ordinary transport, content, auth or provider failures.

import XCTest
@testable import Conduck

final class StreamingRefusalTests: XCTestCase {
    private func classify(_ text: String, status: Int = 400, streaming: Bool = true) -> ClassifiedRemoteAgentFailure? {
        StreamingRefusal.classify(status: status, body: Data(text.utf8), streaming: streaming)
    }

    func testExplicitRefusalHandlesCommonErrorEnvelopesAndBareText() throws {
        for body in [
            #"{"error":"stream is not supported."}"#,
            #"{"error":{"message":"stream is not supported.","code":400}}"#,
            #"{"message":"Streaming not supported for this endpoint."}"#,
            #"{"detail":"The 'stream' parameter is not supported with this model."}"#,
            #"{"error":{"message":"This model doesn't support streaming.","type":"invalid_request_error"}}"#,
            #""stream is not supported.""#,
            "  STREAMING   ISN’T SUPPORTED.\n",
            "Streaming responses are not yet supported.",
            "The “stream” parameter is not supported.",
            "stream=true is not supported",
            "stream must be false",
            "Unsupported parameter: 'stream'"
        ] {
            let failure = try XCTUnwrap(classify(body), body)
            XCTAssertEqual(failure.appError.errorCode, 81, body)
            XCTAssertNil(failure.wireCode, "The frozen adapter contract has no streaming code.")
        }
        XCTAssertEqual(classify(#"{"detail":"Streaming is unsupported"}"#, status: 422)?.appError.errorCode, 81)
    }

    func testExplicitStreamParameterOrCodeDoesNotRequireEnglishProse() {
        for body in [
            #"{"error":{"param":"stream","code":"unsupported_parameter"}}"#,
            #"{"error":{"code":"streaming_not_supported","message":"非対応"}}"#
        ] {
            XCTAssertEqual(classify(body)?.appError.errorCode, 81)
        }
    }

    func testRequiresAnActualStreamAndValidationStatus() {
        let body = #"{"error":{"message":"stream is not supported."}}"#
        XCTAssertNil(classify(body, streaming: false))
        for status in [200, 202, 302, 401, 403, 404, 408, 413, 429, 500, 501, 503] {
            XCTAssertNil(classify(body, status: status), "HTTP \(status)")
        }
    }

    func testSharedClassifierPreservesAdapterPrecedenceAndOptIn() {
        let refusal = Data(#"{"error":{"message":"stream is not supported."}}"#.utf8)
        XCTAssertNil(RemoteAgentClient.classifyBodyError(status: 400, body: refusal))
        let refusalCode = RemoteAgentClient.classifyBodyError(status: 400, body: refusal, streaming: true)
        XCTAssertEqual(refusalCode?.appError.errorCode, 81)

        let specific = Data(#"{"error":{"message":"stream is not supported.","code":"image_unsupported"}}"#.utf8)
        let existing = RemoteAgentClient.classifyBodyError(status: 400, body: specific, streaming: true)
        XCTAssertEqual(existing?.wireCode, .imageUnsupported)
        XCTAssertEqual(existing?.appError.errorCode, AppError.remoteAgentVisionUnsupported.errorCode)
    }

    func testAmbiguousMessagesMetadataAndUnrelatedErrorsFallThrough() {
        for body in [
            "upstream is not supported.",
            "stream_options is not supported.",
            "streaming is not supported for images",
            "Streaming failed. The requested model is not supported.",
            "Streaming is not supported? Check your network.",
            "stream must be true",
            "Unsupported parameter: 'stream_options'",
            "Received prompt: stream is not supported.",
            #"{"error":{"message":"stream is not supported.","param":"stream_options"}}"#,
            #"{"error":"stream is not supported.","param":"stream_options"}"#,
            #"{"error":{"message":"stream is not supported.","code":"image_unsupported"}}"#,
            #"{"error":{"message":"invalid request","metadata":{"raw":"stream is not supported."}}}"#,
            #"{"error":{"param":"stream","code":"invalid_type","message":"Expected a boolean"}}"#,
            #"{"choices":[],"message":"stream is not supported."}"#,
            #"{"error":"stream is not supported.""#,
            #"{"error":"stream is not supported.","padding":""# + String(repeating: "x", count: 20_000) + #""}"#
        ] {
            XCTAssertNil(classify(body), String(body.prefix(100)))
        }
    }
}
