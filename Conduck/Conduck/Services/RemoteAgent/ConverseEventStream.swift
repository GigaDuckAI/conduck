// SPDX-License-Identifier: Apache-2.0

// Incremental chat-completions SSE for one foreground request. A transport
// callback may split a Unicode scalar, a line or an entire event. Keep only
// the unfinished frame, the answer and the few facts the usage ledger accepts.
// Preview deltas are provisional. Only finish() can supply a response to the
// existing decode and persistence path, even when URLSession reports success.

import Foundation

nonisolated struct ConverseEventStream: Sendable {
    static func accepts(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode) && http.mimeType?.lowercased() == "text/event-stream"
    }

    private var received = 0
    private var line: [UInt8] = []
    private var firstLine = true
    private var afterCR = false
    private var event = ""
    private var payload = Data()
    private var pendingFields = false
    private var done = false
    // A framed terminal marker ends the protocol, even on a connection
    // kept open for heartbeats. finish() still validates the answer.
    var receivedDone: Bool { done && !closed }
    // Closing a keep-alive after [DONE] races a peer closing the same
    // connection. Ignore only transport teardown, never certificate errors
    // or an explicit Stop (checked separately by the session owner).
    func endedBeforeClose(_ error: Error?) -> Bool {
        guard receivedDone, let error = error as? URLError else { return false }
        return [.cancelled, .timedOut, .networkConnectionLost].contains(error.code)
    }

    private var closed = false
    private var answer = ""
    private var finishReason: String?
    private var canFinishWithoutDone = true
    private var receivedUsageFooter = false
    private var model: String?
    private var responseID: String?
    private var usage: [String: Int64] = [:]
    private var promptDetails: [String: Int64] = [:]
    private var completionDetails: [String: Int64] = [:]

    init() {}

    private var hasReplyText: Bool { answer.contains { !$0.isWhitespace } }

    /// Only upgrade a known connection failure after valid output. Malformed
    /// input, explicit Stop and certificate failures keep their own verdicts.
    func interrupted(by error: Error?) -> Bool {
        guard !closed, !done, let error = error as? URLError, hasReplyText else { return false }
        return error.code == .networkConnectionLost || error.code == .timedOut
    }

    /// Charge every wire byte, including comments and incomplete lines. Never
    /// turn the partial answer into a valid reply after an earlier parse error.
    mutating func append(_ data: Data) throws -> String? {
        guard !closed else { throw AppError.remoteAgentInvalidResponse }
        closed = true
        guard data.count <= Constants.maxBackgroundResponseBytes - received else {
            throw AppError.remoteAgentInvalidResponse
        }
        received += data.count
        var delta = ""
        for byte in data {
            if afterCR && byte == 10 { afterCR = false; continue }
            afterCR = byte == 13
            if afterCR || byte == 10 {
                try consumeLine(into: &delta)
            } else {
                line.append(byte)
            }
        }
        closed = false
        return delta.isEmpty ? nil : delta
    }

    /// Only [DONE] permits an early close. Some gateways end the HTTP body
    /// after a terminal choice instead. Wait for successful transport completion
    /// so late usage, errors and broken transfers still have their say.
    mutating func finish(cleanEOF: Bool = true) throws -> Data {
        guard !closed else { throw AppError.remoteAgentInvalidResponse }
        closed = true
        // Check before draining: EOF can terminate a literal [DONE] line,
        // but must never supply a missing delimiter for a JSON event.
        let finishedChoice = cleanEOF && canFinishWithoutDone && finishReason != nil
            && line.isEmpty && !pendingFields
        var tail = ""
        if !line.isEmpty { try consumeLine(into: &tail) }
        try consumeEvent(into: &tail)
        guard hasReplyText else { throw AppError.remoteAgentInvalidResponse }
        guard done || finishedChoice else { throw AppError.remoteAgentStreamInterrupted }
        guard tail.isEmpty else {
            throw AppError.remoteAgentInvalidResponse
        }

        var choice: [String: Any] = ["index": 0, "message": ["role": "assistant", "content": answer]]
        choice["finish_reason"] = finishReason
        var body: [String: Any] = ["choices": [choice]]
        body["id"] = responseID
        body["model"] = model
        var counts: [String: Any] = usage
        if !promptDetails.isEmpty { counts["prompt_tokens_details"] = promptDetails }
        if !completionDetails.isEmpty { counts["completion_tokens_details"] = completionDetails }
        if !counts.isEmpty { body["usage"] = counts }
        guard let bytes = try? JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes),
              bytes.count <= Constants.maxBackgroundResponseBytes else {
            throw AppError.remoteAgentInvalidResponse
        }
        return bytes
    }

    private enum Field: String {
        case data, event, id, retry
    }

    private mutating func consumeLine(into delta: inout String) throws {
        defer { line.removeAll(keepingCapacity: true) }
        let bom = firstLine && line.starts(with: [0xEF, 0xBB, 0xBF])
        firstLine = false
        let bytes = line.dropFirst(bom ? 3 : 0)
        if bytes.isEmpty { try consumeEvent(into: &delta); return }
        // Ignore SSE comments (including provider keep-alives), not arbitrary
        // non-SSE text that could be a truncated or misrouted response.
        if bytes.first == 58 { return }
        guard !done, let colon = bytes.firstIndex(of: 58) else {
            throw AppError.remoteAgentInvalidResponse
        }
        pendingFields = true
        var value = bytes[(colon + 1)...]
        if value.first == 32 { value = value.dropFirst() }
        guard let field = Field(rawValue: String(decoding: bytes[..<colon], as: UTF8.self)) else {
            throw AppError.remoteAgentInvalidResponse
        }
        switch field {
        case .data:
            if !payload.isEmpty { payload.append(10) }
            payload.append(contentsOf: value)
        case .event:
            event = String(decoding: value, as: UTF8.self)
            if event == "error" { throw AppError.remoteAgentInvalidResponse }
        case .id, .retry:
            break // Never reconnect or dispatch another turn.
        }
    }

    private mutating func consumeEvent(into delta: inout String) throws {
        defer {
            event = ""
            payload.removeAll(keepingCapacity: true)
            pendingFields = false
        }
        switch event {
        case "hermes.tool.progress", "hermes.status", "ping", "heartbeat": return
        case "", "message", "chat.completion.chunk": break
        default: throw AppError.remoteAgentInvalidResponse
        }
        guard !payload.isEmpty else { return }
        guard !done else { throw AppError.remoteAgentInvalidResponse }
        if payload.elementsEqual("[DONE]".utf8) { done = true; return }
        guard !receivedUsageFooter else { throw AppError.remoteAgentInvalidResponse }
        // JSONSerialization also accepts UTF-16 and UTF-32. A raw NUL cannot
        // be part of a UTF-8 JSON object, even in a string (it must be escaped).
        guard !payload.contains(0),
              let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              Self.value(object["error"]) == nil, object["type"] as? String != "error" else {
            throw AppError.remoteAgentInvalidResponse
        }
        // A provider can report usage in its own final chunk, with no choices.
        if object["choices"] == nil, object["usage"] != nil {
            observeMetadata(in: object)
            return
        }
        guard let choices = object["choices"] as? [[String: Any]] else {
            throw AppError.remoteAgentInvalidResponse
        }
        var seenZero = false
        for choice in choices {
            if let index = choice["index"] {
                guard let numeric = index as? NSNumber,
                      CFGetTypeID(numeric as CFTypeRef) != CFBooleanGetTypeID(),
                      let number = index as? Int, number >= 0 else {
                    throw AppError.remoteAgentInvalidResponse
                }
                if number != 0 { continue }
            } else if choices.count != 1 {
                throw AppError.remoteAgentInvalidResponse
            }
            guard !seenZero, Self.value(choice["error"]) == nil else {
                throw AppError.remoteAgentInvalidResponse
            }
            seenZero = true
            // A legacy text completion, replacement message or tool request
            // can carry output outside delta.content. Don't promote a prefix
            // on the strength of such a choice, or a different response's stop.
            if !matchesReply(object) || Self.value(choice["message"]) != nil
                || Self.value(choice["text"]) != nil || Self.value(choice["tool_calls"]) != nil
                || Self.value(choice["function_call"]) != nil {
                canFinishWithoutDone = false
            }
            // Some proxies forward the model's stop and emit it again when
            // closing. Allow only an empty repeat for the same response.
            // OpenRouter can also repeat the choice on one usage footer.
            if let finishReason {
                guard choices.count == 1, matchesReply(object),
                      choice["finish_reason"] as? String == finishReason,
                      Self.value(choice["message"]) == nil,
                      let part = choice["delta"] as? [String: Any] else {
                    throw AppError.remoteAgentInvalidResponse
                }
                if canFinishWithoutDone, object["usage"] == nil, part.isEmpty, finishReason == "stop",
                   let responseID, object["id"] as? String == responseID,
                   let model, object["model"] as? String == model {
                    continue
                }
                guard let counts = object["usage"] as? [String: Any], !counts.isEmpty,
                      part.keys.allSatisfy({ $0 == "content" || $0 == "role" }),
                      Self.value(part["role"]) == nil || part["role"] as? String == "assistant",
                      Self.value(part["content"]) == nil || part["content"] as? String == "" else {
                    throw AppError.remoteAgentInvalidResponse
                }
                receivedUsageFooter = true
                continue
            }
            if let reason = Self.value(choice["finish_reason"]) {
                // Keep a length-limited reply and its truncation indicator.
                // Tool requests, filters and failures are not completed answers.
                guard let reason = reason as? String, reason == "stop" || reason == "length" else {
                    throw AppError.remoteAgentInvalidResponse
                }
                finishReason = reason
            }
            if finishReason != nil, Self.value(choice["delta"]) == nil { continue }
            guard let part = choice["delta"] as? [String: Any],
                  Self.value(part["error"]) == nil,
                  Self.value(part["role"]) == nil || part["role"] as? String == "assistant" else {
                throw AppError.remoteAgentInvalidResponse
            }
            if Self.value(part["tool_calls"]) != nil || Self.value(part["function_call"]) != nil {
                canFinishWithoutDone = false
            }
            // Neither reasoning fields nor tool arguments are reply text.
            guard let content = Self.value(part["content"]) else { continue }
            guard let string = content as? String else { throw AppError.remoteAgentInvalidResponse }
            delta += string
            answer += string
        }
        observeMetadata(in: object)
    }

    private static func value(_ raw: Any?) -> Any? {
        raw is NSNull ? nil : raw
    }

    private func matchesReply(_ object: [String: Any]) -> Bool {
        if let responseID, let id = object["id"] as? String, id != responseID { return false }
        if let model, let name = object["model"] as? String, name != model { return false }
        return true
    }

    /// Validate optional facts against the original JSON, before re-encoding
    /// can turn a floating-point spelling such as 12.0 into a valid count.
    /// Avoid the second parse on ordinary deltas with repeated id/model.
    private mutating func observeMetadata(in object: [String: Any]) {
        // An unrelated usage-only frame must not reassign the reply or
        // replace its totals. Optional accounting never invalidates text.
        guard matchesReply(object) else { return }
        guard (model == nil && object["model"] is String)
            || (responseID == nil && object["id"] is String)
            || object["usage"] is [String: Any] else { return }
        let fields = GatewayResponseMetadata.parse(payload)
        model = fields.reportedModel ?? model
        responseID = fields.reportedResponseID ?? responseID
        if let n = fields.reportedInputTokens { usage["prompt_tokens"] = n }
        if let n = fields.reportedOutputTokens { usage["completion_tokens"] = n }
        if let n = fields.reportedTotalTokens { usage["total_tokens"] = n }
        if let n = fields.reportedCachedInputTokens { promptDetails["cached_tokens"] = n }
        if let n = fields.reportedCacheWriteInputTokens { promptDetails["cache_write_tokens"] = n }
        if let n = fields.reportedReasoningOutputTokens { completionDetails["reasoning_tokens"] = n }
    }
}
