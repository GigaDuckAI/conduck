// SPDX-License-Identifier: Apache-2.0

// A spoken name selects exactly one configured destination, independent of
// the label the app displays or the anonymous role the model sees. Watch can
// verify the phone's advice against its own live credentials without another
// copy of any connection detail crossing the paired link.

import CryptoKit
import Foundation

nonisolated struct CoordinatorVoiceOption: Codable, Equatable, Sendable {
    let ref: String
    let name: String
    let destination: Data

    static let nameLimit = 16

    // Never truncate two custom labels to the same spoken prefix, or read
    // addresses and arbitrary markup into a cloud speech request. An owner
    // can provide a short local alias for any name outside this vocabulary.
    static func canSpeak(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= nameLimit, name.utf8.count <= 96,
              name.rangeOfCharacter(from: .letters) != nil else { return false }
        let allowed = CharacterSet.alphanumerics.union(.nonBaseCharacters)
            .union(CharacterSet(charactersIn: " -’'"))
        return name.unicodeScalars.allSatisfy(allowed.contains)
    }

    static func stamp(ref: String, url: URL, token: String?, authScheme: RemoteAgentAuthScheme,
                      model: String?, cert: String?) -> Data? {
        // Keep the original stored-profile format stable. Keyless connection
        // readers can represent an unused credential as nil or an empty string.
        let parts: [String?] = [
            "conduck.coordinator.v1", ref, url.absoluteString, model, authScheme.rawValue, cert,
            authScheme == .bearer ? token : nil
        ]
        guard let data = try? JSONEncoder().encode(parts) else { return nil }
        return Data(SHA256.hash(data: data))
    }

    func matches(ref: String, url: URL, token: String?, authScheme: RemoteAgentAuthScheme,
                 model: String?, cert: String?) -> Bool {
        guard self.ref == ref, authScheme != .bearer || token?.isEmpty == false else { return false }
        return destination == Self.stamp(ref: ref, url: url, token: token, authScheme: authScheme,
                                         model: model, cert: cert)
    }
}

extension CoordinatorVoiceOption {
    init?(ref: String, name: String, url: URL, token: String?, authScheme: RemoteAgentAuthScheme,
          model: String?, cert: String?) {
        guard Self.canSpeak(name),
              authScheme != .bearer || token?.isEmpty == false,
              let hash = Self.stamp(ref: ref, url: url, token: token, authScheme: authScheme,
                                    model: model, cert: cert) else { return nil }
        self.init(ref: ref, name: name, destination: hash)
    }
}

nonisolated struct CoordinatorVoiceAdvice: Codable, Equatable, Sendable {
    let options: [CoordinatorVoiceOption]
    let stamp: Data
    let suggestion: Int?
    let speak: Bool
    let voiceStamp: Data?
    // A continuation is valid only for the selected gateway and the exact
    // task tail in this device's request. Automatic is a per-decision grant,
    // never a default for a subsequent clarification or a roster refresh.
    let task: CoordinatorTaskRef?
    let automatic: Bool

    init(options: [CoordinatorVoiceOption], stamp: Data, suggestion: Int?, speak: Bool = false,
         voiceStamp: Data? = nil, task: CoordinatorTaskRef? = nil, automatic: Bool = false) {
        self.options = options
        self.stamp = stamp
        self.suggestion = suggestion
        self.speak = speak
        self.voiceStamp = voiceStamp
        self.task = task
        self.automatic = automatic
    }
}

#if !os(watchOS)
extension CoordinatorVoiceOption {
    init?(candidate: CoordinatorCandidate) {
        let config = candidate.snapshot
        self.init(ref: candidate.ref.rawString, name: candidate.voiceName, url: config.url,
                  token: config.token, authScheme: config.authScheme, model: config.model,
                  cert: config.certFingerprintHex)
    }

    func matches(_ snapshot: SettingsManager.RemoteAgentSnapshot) -> Bool {
        matches(ref: snapshot.ref.rawString, url: snapshot.url, token: snapshot.token,
                authScheme: snapshot.authScheme, model: snapshot.model, cert: snapshot.certFingerprintHex)
    }
}
#endif
