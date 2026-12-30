// SPDX-License-Identifier: Apache-2.0

// Verify the boundaries between provider choices, confirmation, the paired
// voice flow, and auditions that cannot dispatch to a real gateway.

import XCTest
@testable import Conduck

@MainActor
final class CoordinatorRoutingModelTests: XCTestCase {
    private func roster(_ provider: CoordinatorProvider = .decisions,
                        model: String = "fixture/route") -> CoordinatorRoster {
        func candidate(_ backend: RemoteAgentBackend, name: String, task: CoordinatorCapability) -> CoordinatorCandidate {
            .init(snapshot: .init(backend: backend, ref: .builtin(backend), url: URL(string: "https://example.invalid")!,
                                  token: "fixture", authScheme: .bearer, model: nil,
                                  certFingerprintHex: nil, activeSessionID: nil),
                  name: name, profile: .init(included: true, capabilities: [task]))
        }
        let custom = provider == .custom
        let config = CoordinatorConfiguration(provider: provider, model: model,
                                             baseURL: custom ? "https://routing.example.test" : "",
                                             auth: custom ? .none : .bearer)
        return .init(enabled: true, hasPro: true, token: custom ? "" : "fixture", candidates: [
            candidate(.openclaw, name: "Scout", task: .workMail),
            candidate(.hermes, name: "Office", task: .code)
        ], automatic: true, configuration: config)
    }

    func testOnlyDecisionsScoresCanBypassReviewAndNeverForClues() throws {
        for provider in [CoordinatorProvider.chat, .custom] {
            let config = roster(provider)
            XCTAssertFalse(config.automatic)
            let table = try CoordinatorRouter.Table(roster: config, context: .empty)
            let chat = try XCTUnwrap(table.resolve(.init(index: 1, probability: nil)))
            XCTAssertEqual(chat.gatewayIndex, 1)
            XCTAssertFalse(chat.canSendAutomatically)
            XCTAssertNil(table.resolve(.init(index: 1, probability: 1)))
        }
        let table = try CoordinatorRouter.Table(roster: roster(), context: .empty)
        XCTAssertNil(table.resolve(.init(index: 1, probability: nil)))
        XCTAssertTrue(try XCTUnwrap(table.resolve(.init(index: 0, probability: 0.96))).canSendAutomatically)
        XCTAssertFalse(try XCTUnwrap(table.resolve(.init(index: 0, probability: 0.96), clarifying: true)).canSendAutomatically)
        XCTAssertNil(table.resolve(.init(index: 0, probability: 0.93), clarifying: true))
    }

    func testStaleClueIsNeverDisclosedAfterProviderOrModelChange() async throws {
        let start = roster(.chat)
        let first = try await CoordinatorConsultation.resolve(.roster, load: { start }, speak: { false }) { _,_,_,_ in
            XCTFail("Roster refresh sent a message")
            return nil
        }
        for changed in [roster(.chat, model: "fixture/new"), roster(.custom)] {
            let query = CoordinatorVoiceQuery.clue(original: "Check my mail", hint: "work", stamp: first.stamp)
            do {
                _ = try await CoordinatorConsultation.resolve(query, load: { changed }, speak: { false }) { _,_,_,_ in
                    XCTFail("A pending clue reached the replacement model")
                    return nil
                }
                XCTFail("Accepted stale clue")
            } catch {
                XCTAssertEqual(error as? CoordinatorVoiceProblem, .changed)
            }
        }
    }

    func testRoutingAuditionIncludesAnUnclearCaseAndOnlyUsesFreshTasks() async throws {
        let start = roster()
        let run = CoordinatorTestRun(roster: start)
        let expected = run.requests.map(\.expected)
        XCTAssertEqual(expected, [0, 1, nil])
        var calls = 0
        await run.run(load: { start }) { text, _, context in
            XCTAssertEqual(context, .empty)
            XCTAssertFalse(text.isEmpty)
            defer { calls += 1 }
            return calls == 2 ? nil : .init(gatewayIndex: 1, task: nil, canSendAutomatically: true)
        }
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(run.results.values.filter(\.matches).count, 2)
        XCTAssertNil(run.failure)
        run.samples[1].text = " "
        XCTAssertTrue(run.results.isEmpty)
        XCTAssertEqual(run.requests.count, 2)
    }

    func testRoutingAuditionStopsOnConfigurationChangeAndNeverRetries() async {
        let start = roster(.custom)
        let run = CoordinatorTestRun(roster: start)
        var current = start
        var calls = 0
        await run.run(load: { current }) { _,_,_ in
            calls += 1
            current = self.roster()
            return nil
        }
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(run.results.isEmpty)
        XCTAssertEqual(run.failure, .changed)
        let retry = CoordinatorTestRun(roster: start)
        await retry.run(load: { start }) { _,_,_ in
            calls += 1
            throw CoordinatorClientError.invalidResponse
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(retry.failure, .response)
    }

    func testCatalogExcludesExtractorsBatchOnlyAndUnstructuredChat() throws {
        func model(_ id: String, _ path: String, _ output: String, schema: Bool = false) -> [String: Any] {
            ["id": id, "endpoints": ["/api/v1/" + path],
             "supported_parameters": schema ? ["structured_outputs"] : [],
             "architecture": ["input_modalities": ["text"], "output_modalities": [output]]]
        }
        let catalog = try JSONSerialization.data(withJSONObject: ["data": [
            model("batch", "batches", "text", schema: true),
            model("chat", "chat/completions", "text", schema: true),
            model("plain", "chat/completions", "text"),
            model("extract", "extractions", "decisions"),
            model("decision", "decisions", "decisions")
        ]])
        XCTAssertEqual(try CoordinatorModelCatalog.entries(from: catalog, for: .decisions).map(\.id), ["decision"])
        XCTAssertEqual(try CoordinatorModelCatalog.entries(from: catalog, for: .chat).map(\.id), ["chat"])
        XCTAssertThrowsError(try CoordinatorModelCatalog.entries(from: catalog, for: .custom))
    }
}
