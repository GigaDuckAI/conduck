// SPDX-License-Identifier: Apache-2.0

// Coordinator model discovery is public and independent of the gateway
// catalog. Some OpenRouter entries only support batch jobs or extraction,
// even when they list the requested output type.

import Foundation

nonisolated enum CoordinatorModelCatalog {
    nonisolated struct Entry: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
    }

    private nonisolated struct Catalog: Decodable {
        let data: [Model]

        nonisolated struct Model: Decodable {
            let id: String
            let name: String?
            let architecture: Architecture?
            let endpoints: [String]?
            let supported_parameters: [String]?
        }

        nonisolated struct Architecture: Decodable {
            let input_modalities: [String]
            let output_modalities: [String]
        }
    }

    static func models(for provider: CoordinatorProvider) async throws -> [Entry] {
        guard provider != .custom, let base = URL(string: Constants.openRouterBaseURLString) else {
            throw CoordinatorClientError.invalidInput
        }
        let url = base.appending(path: "v1/models").appending(queryItems: [
            URLQueryItem(name: "output_modalities", value: provider == .decisions ? "decisions" : "text")
        ])
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config, delegate: OpenRouterOAuthRedirectRefusal(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: url)
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url,
              data.count <= 12 * 1024 * 1024 else { throw CoordinatorClientError.unavailable }
        return try entries(from: data, for: provider)
    }

    static func entries(from data: Data, for provider: CoordinatorProvider) throws -> [Entry] {
        guard provider != .custom else { throw CoordinatorClientError.invalidInput }
        let decisions = provider == .decisions
        let endpoint = decisions ? "/api/v1/decisions" : "/api/v1/chat/completions"
        var seen = Set<String>()
        let models = try JSONDecoder().decode(Catalog.self, from: data).data.compactMap { model -> Entry? in
            guard let architecture = model.architecture,
                  architecture.input_modalities.contains("text"),
                  architecture.output_modalities.contains(decisions ? "decisions" : "text"),
                  model.endpoints?.contains(endpoint) == true,
                  decisions || model.supported_parameters?.contains("structured_outputs") == true,
                  !model.id.isEmpty, seen.insert(model.id).inserted else { return nil }
            let name = model.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Entry(id: model.id, name: name.isEmpty ? model.id : name)
        }
        guard !models.isEmpty else { throw CoordinatorClientError.unavailable }
        return models.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
