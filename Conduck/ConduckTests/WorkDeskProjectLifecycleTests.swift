// SPDX-License-Identifier: Apache-2.0

// Creation across windows and restoring a project both preserve every
// other active project. Archiving retains membership, bytes and history.

import XCTest
@testable import Conduck

final class WorkDeskProjectLifecycleTests: XCTestCase {
    private let isolated = IsolatedWorkStores()

    override func tearDown() async throws {
        await isolated.cleanUp()
        try await super.tearDown()
    }

    func testRestorationKeepsTheEntireLibraryActiveAndPreservesFiling() async throws {
        let store = isolated.make()
        let material = try await store.upsertDeskMaterial(.init(kind: .note, title: "Keep my filing"))
        let original = WorkDeskProjectRecord(title: "Original")
        let before = try await store.applyWorkDeskMutation(.createProject(original, materialIDs: [material.id]))
        try await store.applyWorkDeskMutation(.archiveProject(id: original.id, isArchived: true))
        let others = (0..<5).map { WorkDeskProjectRecord(title: "Project \($0)") }
        for project in others {
            try await store.applyWorkDeskMutation(.createProject(project, materialIDs: []))
        }
        let restored = try await store.applyWorkDeskMutation(.archiveProject(id: original.id, isArchived: false))
        XCTAssertEqual(Set(restored.projects.filter { !$0.isArchived }.map(\.id)), Set(others.map(\.id) + [original.id]))
        XCTAssertEqual(restored.placements, before.placements)
        let repeated = try await store.applyWorkDeskMutation(.archiveProject(id: original.id, isArchived: false))
        XCTAssertEqual(repeated, restored, "Restoring an already-active project should not rewrite it")
    }

    func testArchivePreservesBytesOrganizationAndConversationHistoryButRefusesNewWork() async throws {
        let store = isolated.make()
        let bytes = Data("Original private material".utf8)
        let material = try await store.upsertDeskMaterial(.init(kind: .file, title: "Reference",
            filename: "reference.txt", mimeType: "text/plain", payload: bytes))
        let project = WorkDeskProjectRecord(title: "Completed", brief: "Keep this context",
            preferredGatewayRef: "openrouter", position: .init(x: 42, y: 75), isPinned: true)
        try await store.applyWorkDeskMutation(.createProject(project, materialIDs: [material.id]))
        let conversation = try await store.createConversation(backend: "openrouter", projectID: project.id)
        let before = try await store.fetchWorkDeskOrganization()
        let archived = try await store.applyWorkDeskMutation(.archiveProject(id: project.id, isArchived: true))
        let saved = try XCTUnwrap(archived.projects.first)
        XCTAssertTrue(saved.isArchived)
        XCTAssertEqual(saved.title, project.title)
        XCTAssertEqual(saved.brief, project.brief)
        XCTAssertEqual(saved.preferredGatewayRef, project.preferredGatewayRef)
        XCTAssertEqual(saved.position, project.position)
        XCTAssertEqual(saved.isPinned, project.isPinned)
        XCTAssertEqual(archived.placements, before.placements)
        let payload = try await store.loadWorkMaterialPayload(id: material.id)
        let preserved = try await store.fetchWorkMaterial(id: material.id)
        let conversations = try await store.fetchProjectConversations(projectID: project.id)
        XCTAssertEqual(payload, bytes)
        XCTAssertEqual(preserved, material)
        XCTAssertEqual(conversations.map(\.id), [conversation.id])

        let loose = try await store.upsertDeskMaterial(.init(kind: .note, title: "New work"))
        do {
            try await store.applyWorkDeskMutation(.assign(materialIDs: [loose.id], projectID: project.id))
            XCTFail("An archived project cannot accept new filing")
        } catch { XCTAssertEqual(error as? WorkDeskStoreError, .projectArchived) }
        do {
            _ = try await store.createConversation(backend: "openrouter", projectID: project.id)
            XCTFail("An archived project cannot start a new handoff")
        } catch { XCTAssertEqual(error as? WorkDeskStoreError, .projectArchived) }
        let unchanged = try await store.fetchWorkDeskOrganization()
        XCTAssertEqual(unchanged, archived)
        // Archiving does not prevent correcting a project's title.
        let renamed = try await store.applyWorkDeskMutation(.updateProject(id: project.id,
            title: "Completed client work", brief: saved.brief, preferredGatewayRef: saved.preferredGatewayRef))
        XCTAssertEqual(renamed.projects.first?.isArchived, true)
    }

    func testSimultaneousWindowsCanBothCreateActiveProjects() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("work-projects-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = isolated.make(storeURL: directory.appendingPathComponent("store.sqlite"))
        let second = isolated.make(storeURL: directory.appendingPathComponent("store.sqlite"))
        let existing = (0..<3).map { WorkDeskProjectRecord(title: "Existing \($0)") }
        for project in existing {
            try await first.applyWorkDeskMutation(.createProject(project, materialIDs: []))
        }
        _ = try await second.fetchWorkDeskOrganization()
        let left = WorkDeskProjectRecord(title: "First window")
        let right = WorkDeskProjectRecord(title: "Second window")
        async let addLeft = first.applyWorkDeskMutation(.createProject(left, materialIDs: []))
        async let addRight = second.applyWorkDeskMutation(.createProject(right, materialIDs: []))
        _ = try await (addLeft, addRight)
        let snapshot = try await first.fetchWorkDeskOrganization()
        XCTAssertEqual(Set(snapshot.projects.filter { !$0.isArchived }.map(\.id)), Set(existing.map(\.id) + [left.id, right.id]))
        try await second._unloadForTesting()
        try await first._unloadForTesting()
    }

    @MainActor
    func testProjectEditorRetainsSelectionInALargeLibrary() async throws {
        let store = isolated.make()
        let material = try await store.upsertDeskMaterial(.init(kind: .note, title: "Selected"))
        let organization = WorkDeskOrganization(store: store)
        for index in 0..<4 { _ = await organization.createProject(title: "Existing \(index)") }
        XCTAssertEqual(organization.activeProjects.count, 4)
        let workspace = WorkDeskWorkspaceState(organization: organization)
        workspace.selectedIDs = [material.id]
        workspace.beginProject(materialIDs: [material.id], position: .init(x: 50, y: 75))
        let editor = try XCTUnwrap(workspace.projectEditor)
        XCTAssertEqual(editor.materialIDs, [material.id])
        XCTAssertEqual(workspace.selectedIDs, [material.id])
        XCTAssertNil(organization.errorMessage)
    }
}
