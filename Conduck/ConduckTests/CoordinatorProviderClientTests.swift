// SPDX-License-Identifier: Apache-2.0

// Compare the outgoing question across wire formats. All routes, models
// and replies are synthetic. URLProtocol intercepts every network test.

import XCTest
@testable import Conduck

@MainActor
final class CoordinatorProviderClientTests: XCTestCase {
    private let roles = ["Office calendar", "Family calendar"]
    private let task = CoordinatorClient.Topic(index: 1, opening: "Anything on Saturday?", active: true)
    private let hosted = CoordinatorConfiguration(provider: .chat, model: "example/chat")
    private let custom = CoordinatorConfiguration(provider: .custom, model: "local", baseURL: "https://example.org/api/v1")

    private func request(_ configuration: CoordinatorConfiguration, token: String = "fixture",
                         tasks: [CoordinatorClient.Topic] = [], hint: String? = nil) throws -> URLRequest {
        try CoordinatorClient.routingRequest(text: "And Sunday?", roles: roles, tasks: tasks,
                                             token: token, configuration: configuration, clarification: hint)
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testDecisionOverrideKeepsTaskAndAskLabelsAndUsesSelectedModel() throws {
        let original = try request(.init(), tasks: [task])
        let changed = try request(.init(model: "example/selector"), tasks: [task])
        XCTAssertEqual(changed.url, original.url)
        XCTAssertEqual(changed.url?.path, "/api/v1/decisions")
        var decoded = try body(changed)
        XCTAssertEqual(decoded["model"] as? String, "example/selector")
        decoded["model"] = "google/gemini-decision-2"
        XCTAssertTrue(try (body(original) as NSDictionary).isEqual(to: decoded))
    }

    func testOpenRouterChatUsesClosedTaskChoicesWithoutPassingGatewayToolsOrHistory() throws {
        let result = try request(hosted, tasks: [task])
        XCTAssertEqual(result.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual(result.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(result.value(forHTTPHeaderField: "X-OpenRouter-Title"), "Conduck")
        let object = try body(result)
        XCTAssertEqual(object["model"] as? String, "example/chat")
        XCTAssertEqual(object["provider"] as? [String: Bool], ["require_parameters": true, "allow_fallbacks": false])
        XCTAssertNil(object["tools"])
        let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
        XCTAssertEqual(messages.compactMap { $0["role"] }, ["system", "user"])
        let text = try XCTUnwrap(messages.last?["content"])
        let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let input = try XCTUnwrap(data["state"] as? String)
        XCTAssertTrue(input.contains("Task 1 (role B): Anything on Saturday?"))
        XCTAssertTrue(input.contains("FOCUS: Task 1\nMESSAGE: And Sunday?"))
        let criteria = try XCTUnwrap(data["criteria"] as? [String: String])
        XCTAssertTrue(try XCTUnwrap(criteria["C"]).contains("Resume task 1"))
        XCTAssertTrue(try XCTUnwrap(criteria["D"]).contains("Ask"))
        let format = try XCTUnwrap(object["response_format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "json_schema")
        let definition = try XCTUnwrap(format["json_schema"] as? [String: Any])
        XCTAssertEqual(definition["strict"] as? Bool, true)
        let schema = try XCTUnwrap(definition["schema"] as? [String: Any])
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        XCTAssertEqual(schema["required"] as? [String], ["choice"])
        let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
        XCTAssertEqual(properties["choice"]?["enum"] as? [String], ["A", "B", "C", "D"])
    }

    func testCustomClarificationUsesOnlyExplicitCustomAuthAndNoHostedFields() throws {
        let result = try request(custom, hint: "Family")
        XCTAssertEqual(result.url?.absoluteString, "https://example.org/api/v1/chat/completions")
        XCTAssertNil(result.value(forHTTPHeaderField: "X-OpenRouter-Title"))
        XCTAssertEqual(result.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        let object = try body(result)
        XCTAssertNil(object["provider"])
        let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
        XCTAssertTrue(try XCTUnwrap(messages.first?["content"]).contains("unchanged first draft"))
        let text = try XCTUnwrap(messages.last?["content"])
        XCTAssertTrue(text.contains("Original request: And Sunday?"))
        XCTAssertTrue(text.contains("Gateway clarification: Family"))
        XCTAssertThrowsError(try request(custom, token: ""))
        XCTAssertThrowsError(try request(custom, tasks: [task], hint: "Family"))
        var keyless = custom
        keyless.auth = .none
        XCTAssertNil(try request(keyless, token: "").value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(try request(keyless).value(forHTTPHeaderField: "Authorization"))
        keyless.baseURL = "http://example.org"
        XCTAssertThrowsError(try request(keyless))
    }

    private func completion(_ content: String, reason: String = "stop",
                            extra: [String: Any] = [:]) throws -> Data {
        var message: [String: Any] = ["role": "assistant", "content": content]
        message.merge(extra) { _, value in value }
        return try JSONSerialization.data(withJSONObject: [
            "choices": [["finish_reason": reason, "message": message] as [String: Any]]
        ])
    }

    func testChatDecodingRejectsContradictoryOrInventedChoicesAndHonorsAsk() throws {
        for invalid in [
            #"{"choice":"D"}"#, #"{"choice":"A","choice":"B"}"#,
            #"{"choice":"A","confidence":1}"#, #"{"choice":"A","send":true}"#,
            #"{"choice":["B"]}"#, #"{"choice":"A"} trailing words"#, "B"
        ] {
            XCTAssertThrowsError(try CoordinatorClient.chatDecision(from: completion(invalid), optionCount: 2))
        }
        let choice = #"{"choice":"B"}"#
        for invalid in [
            try completion(choice, reason: "length"),
            try completion(choice, extra: ["refusal": "No"]),
            try completion(choice, extra: ["tool_calls": [["id": "test"]]])
        ] {
            XCTAssertThrowsError(try CoordinatorClient.chatDecision(from: invalid, optionCount: 2))
        }
        let ask = try completion(#"{"choice":"C"}"#)
        XCTAssertNil(try CoordinatorClient.chatDecision(from: ask, optionCount: 2))
        XCTAssertEqual(try CoordinatorClient.chatDecision(from: ask, optionCount: 3)?.index, 2)
    }

    func testChatSuggestionHasNoScoreAndAnIncompatibleEndpointNeverFallsBack() async throws {
        let client = CoordinatorClient(testing: MockURLProtocol.self)
        defer { MockURLProtocol.requestHandler = nil }
        let reply = try completion(" {\n  \"choice\" : \"B\"\n } ")
        for status in [200, 400] {
            let onePost = expectation(description: "Only the selected model receives the routing request")
            onePost.assertForOverFulfill = true
            MockURLProtocol.requestHandler = { request in
                onePost.fulfill()
                XCTAssertEqual(request.url?.host, "example.org")
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                return (response, reply)
            }
            do {
                let result = try await client.decide(text: "Family schedule", roles: roles, tasks: [],
                                                     token: "fixture", configuration: custom)
                XCTAssertEqual(status, 200)
                XCTAssertEqual(result?.index, 1)
                XCTAssertNil(result?.probability)
            } catch {
                XCTAssertEqual(status, 400)
                XCTAssertEqual(error as? CoordinatorClientError, .unavailable)
            }
            await fulfillment(of: [onePost], timeout: 1)
        }
    }
}
