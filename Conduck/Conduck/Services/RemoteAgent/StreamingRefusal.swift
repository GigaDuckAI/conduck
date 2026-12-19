// SPDX-License-Identifier: Apache-2.0

// A one-off retry without streaming only makes sense when the request asked
// for streaming and the endpoint explicitly refused that option. Run after
// the shared adapter-code and body classifier. Never inspect a successful
// reply, an interrupted stream, or nested provider diagnostics for hints.

import Foundation

nonisolated enum StreamingRefusal {
    static func classify(status: Int, body: Data, streaming: Bool) -> ClassifiedRemoteAgentFailure? {
        guard streaming, status == 400 || status == 422,
              !body.isEmpty, body.count <= 16 * 1024 else { return nil }
        let value: Any
        if let json = try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed) {
            value = json
        } else {
            guard let text = String(data: body, encoding: .utf8) else { return nil }
            value = text
        }
        guard isRefusal(value) else { return nil }
        return ClassifiedRemoteAgentFailure(appError: .remoteAgentStreamingUnsupported, wireCode: nil)
    }

    private static func isRefusal(_ value: Any) -> Bool {
        if let text = value as? String { return matches(text) }
        guard let envelope = value as? [String: Any], envelope["choices"] == nil else { return false }
        let error = envelope["error"] ?? envelope
        let fields = (error as? [String: Any]) ?? envelope

        // A refusal of stream_options (e.g. include_usage) says nothing
        // about whether this endpoint accepts stream itself.
        let param = fields["param"] as? String
        if let raw = fields["param"], !(raw is NSNull), param != "stream" { return false }
        if let code = fields["code"] as? String {
            if AdapterWireCode(rawValue: code) != nil { return false }
            switch code {
            case "stream_not_supported", "streaming_not_supported", "stream_unsupported", "streaming_unsupported",
                 "unsupported_streaming":
                return true
            case "unsupported_parameter", "unknown_parameter":
                if param == "stream" { return true }
            default:
                break
            }
        }
        if let text = error as? String { return matches(text) }
        guard error is [String: Any] else { return false }
        guard let message = (fields["message"] ?? fields["detail"]) as? String else { return false }
        return matches(message)
    }

    /// Match the entire short reason. An echoed prompt, an unrelated
    /// unsupported parameter or a stream transport error must fall through.
    private static func matches(_ text: String) -> Bool {
        guard text.utf8.count <= 512 else { return false }
        let reason = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "doesn't", with: "does not")
            .replacingOccurrences(of: "isn't", with: "is not")
            .replacingOccurrences(of: #"['"`‘“](streaming|stream|true|false)['"`”]"#, with: "$1", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let option = #"(?:stream(?:ing)?(?: parameter| mode| responses?| requests?)?|stream ?[:=] ?true)"#
        let target = #"(?:this|the(?: selected| current)?) (?:model|endpoint|api|provider|server|request)"#
        let refusal = #"(?:(?:is|are) )?(?:(?:currently )?not (?:yet )?supported|unsupported)"#
        let patterns = [
            #"^(?:unsupported parameter: )?(?:the )?\#(option) \#(refusal)(?: (?:for|with|on|by) \#(target))?[.!]?$"#,
            #"^\#(target) does not support (?:the )?\#(option)[.!]?$"#,
            #"^(?:(?:unsupported|unknown|unrecognized) parameter: stream|stream must be false)[.!]?$"#
        ]
        return patterns.contains { reason.range(of: $0, options: .regularExpression) != nil }
    }
}
