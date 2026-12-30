// SPDX-License-Identifier: Apache-2.0

// The Coordinator chooses a destination independently of the model that will
// answer. Only a Decisions response supplies scores for automatic delivery.
// Credentials stay out of this device-local configuration.

import Foundation
import Security

nonisolated enum CoordinatorProvider: String, Codable, Equatable, CaseIterable, Sendable {
    case decisions, chat, custom
}

/// One local credential, bound to the exact endpoint inside the Keychain
/// payload. If the defaults and Keychain writes are ever interrupted, the
/// old URL cannot receive a new server's token, or vice versa.
nonisolated struct CoordinatorCredentialStore: Sendable {
    static let account = "coordinator.custom"
    let secrets: any SecretStore

    private struct Credential: Codable, Sendable {
        let endpoint: String
        let token: String
    }

    private var query: [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainServiceName,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: false
        ]
        #if os(macOS)
        attributes[kSecUseDataProtectionKeychain as String] = true
        #endif
        return attributes
    }

    func token(for url: URL) -> String? {
        var read = query
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = secrets.copyMatching(read)
        guard status == errSecSuccess, let data = result as? Data,
              let value = try? JSONDecoder().decode(Credential.self, from: data),
              value.endpoint == url.absoluteString else { return nil }
        return value.token
    }

    func save(_ token: String, for url: URL) -> Bool {
        let value = Credential(endpoint: url.absoluteString, token: token)
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }),
              let data = try? JSONEncoder().encode(value) else { return false }
        let status = secrets.update(query, attributes: [kSecValueData as String: data])
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return secrets.add(add) == errSecSuccess
    }

    func clear() -> Bool {
        let status = secrets.delete(query)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

nonisolated struct CoordinatorConfiguration: Equatable, Codable, Sendable {
    static let defaultModel = CoordinatorClient.defaultModel

    var provider: CoordinatorProvider = .decisions
    var model: String = Self.defaultModel
    var baseURL: String = ""
    var auth: RemoteAgentAuthScheme = .bearer

    var supportsAutomatic: Bool { provider == .decisions && isValid }

    var isValid: Bool {
        guard !model.isEmpty, model == model.trimmingCharacters(in: .whitespacesAndNewlines),
              model.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        switch provider {
        case .decisions, .chat: return baseURL.isEmpty && auth == .bearer
        case .custom: return chatURL != nil
        }
    }

    /// Accept a server root, a reverse-proxy prefix or the pasted OpenAI
    /// endpoint. Never retain a query or credentials in a settings URL.
    var chatURL: URL? {
        guard provider == .custom,
              baseURL.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let input = EndpointURLPolicy.admissibleURL(from: baseURL),
              var parts = URLComponents(url: input, resolvingAgainstBaseURL: false),
              parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        guard let root = parts.url, EndpointURLPolicy.isAdmissible(root) else { return nil }
        let segments = root.pathComponents
        if segments.suffix(3).elementsEqual(["v1", "chat", "completions"]) { return root }
        return root.appending(path: segments.last == "v1" ? "chat/completions" : "v1/chat/completions")
    }
}
