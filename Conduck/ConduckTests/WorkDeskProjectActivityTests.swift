// SPDX-License-Identifier: Apache-2.0

// Project activity depends on the state of the destination, regardless of
// the number of sibling projects. Archiving pauses new work while keeping
// already accepted turns, reply files and material locations intact.

import XCTest
@testable import Conduck

final class WorkDeskProjectActivityTests: XCTestCase {
    private let isolated = IsolatedWorkStores()

    override func tearDown() async throws {
        await isolated.cleanUp()
        try await super.tearDown()
    }

    func testColorEditsPreserveArchiveAndOtherProjects() async throws {
        let store = isolated.make()
        let projects = try await createProjects(5, store: store)
        let archived = try await store.applyWorkDeskMutation(.archiveProject(id: projects[0].id, isArchived: true))

        for (id, color) in [(projects[0].id, WorkDeskProjectColor.sage), (projects[1].id, .blue)] {
            let before = try await store.fetchWorkDeskOrganization()
            let changed = try await store.applyWorkDeskMutation(.setProjectColor(id: id, color: color))
            for old in before.projects {
                let after = try XCTUnwrap(changed.projects.first { $0.id == old.id })
                var expected = old
                if old.id == id {
                    expected.color = color
                    expected.updatedAt = after.updatedAt
                }
                XCTAssertEqual(after, expected, "Color metadata cannot reactivate a project or change its siblings")
            }
            XCTAssertEqual(changed.projects.filter { !$0.isArchived }.count, 4)
            XCTAssertEqual(changed.projects.first { $0.id == projects[0].id }?.archivedAt,
                           archived.projects.first { $0.id == projects[0].id }?.archivedAt)
        }
    }

    func testVoicePublicationAndReplayFileWordsInTheChosenProject() async throws {
        let store = isolated.make()
        let projects = try await createProjects(4, store: store)
        let captureID = UUID()
        let outcome = try await WorkVoiceCaptureCoordinator.publishTranscript("Keep pending words", forCapture: captureID,
            createdAt: Date(), projectID: projects[3].id, store: store)
        XCTAssertEqual(outcome, .wordsPublished(materialID: captureID))
        let replay = try await WorkVoiceCaptureCoordinator.publishTranscript("Keep pending words", forCapture: captureID,
            createdAt: Date(), projectID: projects[3].id, store: store)
        XCTAssertEqual(replay, outcome)
        let snapshot = try await store.fetchWorkDeskOrganization()
        XCTAssertEqual(snapshot.placements[captureID]?.projectID, projects[3].id)
        XCTAssertEqual(snapshot.projects.filter { !$0.isArchived }.count, 4)
    }

    func testReplyFilesArrivingAfterArchiveStillJoinTheirOriginalProject() async throws {
        let store = isolated.make()
        let projects = try await createProjects(4, store: store)
        let conversation = try await store.createConversation(backend: "hermes", projectID: projects[3].id)
        try await store.applyWorkDeskMutation(.archiveProject(id: projects[3].id, isArchived: true))
        let bytes = Data("Late output".utf8)
        _ = try await store.appendMessage(role: "agent", text: "Result", conversationID: conversation.id, sourceDevice: "test",
            attachments: [.init(mimeType: "text/plain", filename: "result.txt", data: bytes, thumbnailData: nil,
                width: 0, height: 0, byteSize: bytes.count, sequence: 0)])
        await store.reconcileProjectResults()
        let desk = try await store.fetchWorkItem(id: Constants.workboardDeskItemID)
        let result = try XCTUnwrap(desk?.materials.first)
        let payload = try await store.loadWorkMaterialPayload(id: result.id)
        let snapshot = try await store.fetchWorkDeskOrganization()
        XCTAssertEqual(payload, bytes)
        XCTAssertEqual(snapshot.placements[result.id]?.projectID, projects[3].id)
        XCTAssertEqual(snapshot.projects.filter(\.isArchived).map(\.id), [projects[3].id])
    }

    func testArchivedProjectsRejectNewTurnsAndPreserveAcceptedDelivery() async throws {
        let store = isolated.make()
        let project = try await createProjects(5, store: store)[4]
        let conversation = try await store.createConversation(backend: "openrouter", projectID: project.id)
        let accepted = try await store.appendMessage(id: UUID(), role: "user", text: "Accepted before archive",
            conversationID: conversation.id, sourceDevice: "test", status: "sending")
        try await store.applyWorkDeskMutation(.archiveProject(id: project.id, isArchived: true))
        do {
            _ = try await store.appendMessage(role: "user", text: "Another project turn",
                conversationID: conversation.id, sourceDevice: "test")
            XCTFail("An archived project must be restored before accepting new work")
        } catch { XCTAssertEqual(error as? WorkDeskStoreError, .projectArchived) }
        let replay = try await store.appendMessage(id: accepted.id, role: "user", text: "Accepted before archive",
            conversationID: conversation.id, sourceDevice: "test")
        XCTAssertEqual(replay, accepted, "Duplicate delivery remains idempotent after archive")
        _ = try await store.appendMessage(role: "agent", text: "Already dispatched reply",
            conversationID: conversation.id, sourceDevice: "test")
        let history = try await store.fetchMessages(for: conversation.id)
        XCTAssertEqual(history.map(\.text), ["Accepted before archive", "Already dispatched reply"])
        try await store.applyWorkDeskMutation(.archiveProject(id: project.id, isArchived: false))
        _ = try await store.appendMessage(role: "user", text: "Restored project turn",
            conversationID: conversation.id, sourceDevice: "test")
    }

    func testArchivedRetryKeepsFailedAttemptIntactUntilProjectIsRestored() async throws {
        let store = isolated.make()
        let project = try await createProjects(5, store: store)[4]
        let conversation = try await store.createConversation(backend: "openrouter", projectID: project.id)
        let message = try await store.appendMessage(role: "user", text: "Previously failed",
            conversationID: conversation.id, sourceDevice: "test", status: "sending")
        try await store.updateStatus(messageID: message.id, status: "failed")
        let before = try await store.fetchMessages(for: conversation.id)
        try await store.applyWorkDeskMutation(.archiveProject(id: project.id, isArchived: true))
        let denied = await store.beginRetry(messageID: message.id)
        XCTAssertFalse(denied)
        let after = try await store.fetchMessages(for: conversation.id)
        XCTAssertEqual(after, before, "Refusal must not mint an attempt or clear the failed state")
        do {
            try await store.validateConversationProjectActivity(conversationID: conversation.id)
            XCTFail("The retry caller needs the restore remedy")
        } catch { XCTAssertEqual(error as? WorkDeskStoreError, .projectArchived) }
        try await store.applyWorkDeskMutation(.archiveProject(id: project.id, isArchived: false))
        let claimed = await store.beginRetry(messageID: message.id)
        XCTAssertTrue(claimed)
        let claimedMessages = try await store.fetchMessages(for: conversation.id)
        let retried = try XCTUnwrap(claimedMessages.first)
        XCTAssertEqual(retried.status, "sending")
        XCTAssertNotEqual(retried.deliveryAttemptID, before.first?.deliveryAttemptID)
    }

    func testLocationTransfersAndUndoCannotAddMembershipToArchivedProjects() async throws {
        let store = isolated.make()
        let projects = try await createProjects(4, store: store)
        let target = projects[0].id
        let existing = try await store.upsertDeskMaterial(.init(kind: .note, title: "Already filed"), projectID: target)
        let incoming = try await store.upsertDeskMaterial(.init(kind: .note, title: "Keep this loose"))
        try await store.applyWorkDeskMutation(.archiveProject(id: target, isArchived: true))
        let before = try await store.fetchWorkDeskOrganization()
        let mutations: [WorkDeskMutation] = [
            .addLocations(materialIDs: [incoming.id], to: .project(target), positions: [:], expected: nil),
            .moveLocations(materialIDs: [incoming.id], from: .home, to: .project(target), positions: [:], expected: nil),
            .moveAndReorderLocations(materialIDs: [incoming.id], from: .home, to: .project(target),
                relativeTo: existing.id, placement: .before, orderedMaterialIDs: [existing.id], expected: nil),
            .restoreLocations([incoming.id: [.init(materialID: incoming.id, location: .project(target), position: nil)]],
                expected: [incoming.id: before.locations(for: incoming.id)])
        ]
        for mutation in mutations {
            do {
                _ = try await store.applyWorkDeskMutation(mutation)
                XCTFail("Every new target membership must honor project admission")
            } catch {
                XCTAssertEqual(error as? WorkDeskStoreError, .projectArchived)
            }
            let after = try await store.fetchWorkDeskOrganization()
            XCTAssertEqual(after, before)
        }
        let stillOwned = try await store.applyWorkDeskMutation(.addLocations(materialIDs: [existing.id],
            to: .project(target), positions: [:], expected: nil))
        XCTAssertEqual(stillOwned.locations(for: existing.id).map(\.location), [.project(target)])
        let positioned = try await store.applyWorkDeskMutation(.positionLocations(positions: [existing.id: .init(x: 21, y: 34)],
            at: .project(target), expected: nil))
        XCTAssertEqual(positioned.locations(for: existing.id).first?.position, .init(x: 21, y: 34))
        let removed = try await store.applyWorkDeskMutation(.removeLocations(materialIDs: [existing.id],
            from: .project(target), expected: nil))
        XCTAssertEqual(removed.locations(for: existing.id).map(\.location), [.home])
    }

    private func createProjects(_ count: Int, store: ConversationStore) async throws -> [WorkDeskProjectRecord] {
        let projects = (0..<count).map { WorkDeskProjectRecord(title: "Project \($0)") }
        for project in projects { try await store.applyWorkDeskMutation(.createProject(project, materialIDs: [])) }
        return projects
    }
}
