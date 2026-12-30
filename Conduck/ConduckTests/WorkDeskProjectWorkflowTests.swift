// SPDX-License-Identifier: Apache-2.0

// Exercise project creation, draft recovery and organizational changes through
// the workspace. Large libraries should behave like smaller ones, including
// the distinction between active and archived destinations.

import XCTest
@testable import Conduck

@MainActor
final class WorkDeskProjectWorkflowTests: XCTestCase {
    private let isolated = IsolatedWorkStores()

    override func tearDown() async throws {
        await isolated.cleanUp()
        try await super.tearDown()
    }

    func testCreatingFourthProjectMovesSelectedHomeMaterialWithoutChangingIt() async throws {
        let store = isolated.make()
        let material = try await store.upsertDeskMaterial(.init(kind: .note, title: "Selected idea"))
        for index in 0..<3 {
            try await store.applyWorkDeskMutation(.createProject(.init(title: "Project \(index)"), materialIDs: []))
        }
        let organization = WorkDeskOrganization(store: store)
        await organization.reload()
        let original = organization.locationTokens(for: [material.id])
        let created = await organization.createProject(title: "Preserved name", materialIDs: [material.id],
            from: .home, expected: original)
        let projectID = try XCTUnwrap(created)
        XCTAssertEqual(organization.projects.count, 4)
        XCTAssertTrue(organization.contains(materialID: material.id, at: .project(projectID)))
        XCTAssertFalse(organization.contains(materialID: material.id, at: .home))
        let preserved = try await store.fetchWorkMaterial(id: material.id)
        XCTAssertEqual(preserved, material)
    }

    func testProjectAdmissionRejectsArchivedProjectAndPreservesRetainedRequestThroughRestore() async throws {
        let store = isolated.make()
        let project = WorkDeskProjectRecord(title: "Project")
        try await store.applyWorkDeskMutation(.createProject(project, materialIDs: []))
        let organization = WorkDeskOrganization(store: store)
        await organization.reload()
        let workspace = WorkDeskWorkspaceState(organization: organization, conversationStore: store,
            draftStore: .init(storage: InMemoryWorkDeskBriefDraftStorage()))
        workspace.setRefreshActive(true)
        workspace.selectScope(.project(project.id))
        XCTAssertTrue(workspace.beginConversation(resolver: .init()))
        let draft = try XCTUnwrap(workspace.briefDrafts[project.id])
        draft.brief = "Keep my unsent request"
        workspace.preparingProjectID = nil
        let archived = await organization.setProjectArchived(true, id: project.id)
        XCTAssertTrue(archived)
        XCTAssertFalse(workspace.beginConversation(resolver: .init()))
        XCTAssertNil(workspace.preparingProjectID)
        XCTAssertTrue(workspace.briefDrafts[project.id] === draft)
        XCTAssertEqual(draft.brief, "Keep my unsent request")
        XCTAssertEqual(workspace.displayedScope, .project(project.id), "Archiving must leave project browsing available")
        workspace.selectConversation(UUID(), projectID: project.id)
        XCTAssertTrue(workspace.isShowingConversation)
        XCTAssertTrue(workspace.showsProjectAccessRecovery, "An archived conversation keeps its restore affordance")
        workspace.selectScope(.project(project.id))
        workspace.search = "Find a material"
        XCTAssertEqual(workspace.displayedScope, .all)
        XCTAssertNil(WorkboardCaptureDestination(workspace: workspace).projectID, "Global search still captures into Home")
        XCTAssertFalse(workspace.showsProjectAccessRecovery, "Archived navigation must not block Home search")
        workspace.search = ""
        let restored = await organization.setProjectArchived(false, id: project.id)
        XCTAssertTrue(restored)
        XCTAssertTrue(workspace.beginConversation(resolver: .init()))
        XCTAssertTrue(workspace.briefDrafts[project.id] === draft)
        XCTAssertEqual(draft.brief, "Keep my unsent request")
    }

    func testMaterialActionsReachEveryActiveProjectAndHome() async throws {
        let store = isolated.make()
        let material = try await store.upsertDeskMaterial(.init(kind: .note, title: "Preserved idea"))
        var projects: [WorkDeskProjectRecord] = []
        for index in 0..<6 {
            let project = WorkDeskProjectRecord(title: "Project \(index)")
            try await store.applyWorkDeskMutation(.createProject(project, materialIDs: index == 0 ? [material.id] : []))
            projects.append(project)
        }
        let organization = WorkDeskOrganization(store: store)
        await organization.reload()
        let workspace = WorkDeskWorkspaceState(organization: organization, conversationStore: store,
            draftStore: .init(storage: InMemoryWorkDeskBriefDraftStorage()))
        workspace.setRefreshActive(true)
        workspace.selectScope(.project(projects[0].id))
        let actions = WorkDeskMaterialOrganizationActions(workspace: workspace, materialID: material.id,
            sourceLocation: .project(projects[0].id))
        XCTAssertTrue(actions.canStartConversation)
        let otherProjects = Set(projects.dropFirst().map(\.id))
        XCTAssertEqual(Set(actions.destinations.map(\.id)), otherProjects)
        XCTAssertEqual(Set(actions.additionalDestinations.map(\.id)), otherProjects)
        let added = await actions.add(to: projects[5].id)
        XCTAssertTrue(added)
        XCTAssertFalse(actions.additionalDestinations.contains { $0.id == projects[5].id })
        XCTAssertTrue(actions.canMoveHome)
        let moved = await actions.move(to: nil)
        XCTAssertTrue(moved)
        XCTAssertTrue(organization.contains(materialID: material.id, at: .home))
        XCTAssertTrue(organization.contains(materialID: material.id, at: .project(projects[5].id)))
        XCTAssertFalse(organization.contains(materialID: material.id, at: .project(projects[0].id)))
    }

    func testUndoFromPreviewRestoresMembershipWithoutClosingThePreview() async throws {
        let store = isolated.make()
        let material = try await store.upsertDeskMaterial(.init(kind: .note, title: "Temporarily on Home"))
        let projects = (0..<4).map { WorkDeskProjectRecord(title: "Project \($0)") }
        for (index, project) in projects.enumerated() {
            try await store.applyWorkDeskMutation(.createProject(project, materialIDs: index == 0 ? [material.id] : []))
        }
        let organization = WorkDeskOrganization(store: store)
        await organization.reload()
        let workspace = WorkDeskWorkspaceState(organization: organization, conversationStore: store,
            draftStore: .init(storage: InMemoryWorkDeskBriefDraftStorage()))
        workspace.setRefreshActive(true)
        workspace.projectPreview.toggle(projectID: projects[0].id,
            anchor: CGRect(x: 20, y: 40, width: 180, height: 220), materialCount: 1)
        let preview = try XCTUnwrap(workspace.projectPreview.request)
        let moved = await organization.move(materialIDs: [material.id], from: .project(projects[0].id), to: .home)
        XCTAssertTrue(moved)
        let receipt = try XCTUnwrap(organization.lastLocationUndo)
        workspace.organizationUndo.receive(receipt, organization: organization, manager: nil)
        await workspace.organizationUndo.undoLatest(organization: organization)
        XCTAssertEqual(workspace.projectPreview.request, preview)
        XCTAssertEqual(organization.locations(for: material.id).map(\.location), [.project(projects[0].id)])
        XCTAssertEqual(organization.activeProjects.count, 4)
    }

    func testArchivedDestinationsStayBrowsableButLeaveMoveAndAddMenus() async throws {
        let store = isolated.make()
        let material = try await store.upsertDeskMaterial(.init(kind: .note, title: "Idea"))
        let source = WorkDeskProjectRecord(title: "Source")
        let archived = WorkDeskProjectRecord(title: "Archived destination")
        let active = WorkDeskProjectRecord(title: "Active destination")
        for project in [source, archived, active] {
            try await store.applyWorkDeskMutation(.createProject(project, materialIDs: project.id == source.id ? [material.id] : []))
        }
        try await store.applyWorkDeskMutation(.archiveProject(id: archived.id, isArchived: true))
        let organization = WorkDeskOrganization(store: store)
        await organization.reload()
        let workspace = WorkDeskWorkspaceState(organization: organization, conversationStore: store,
            draftStore: .init(storage: InMemoryWorkDeskBriefDraftStorage()))
        workspace.setRefreshActive(true)
        let actions = WorkDeskMaterialOrganizationActions(workspace: workspace, materialID: material.id,
            sourceLocation: .project(source.id))
        XCTAssertEqual(actions.destinations.map(\.id), [active.id])
        XCTAssertEqual(actions.additionalDestinations.map(\.id), [active.id])
        XCTAssertEqual(organization.archivedProjects.map(\.id), [archived.id])
        workspace.selectScope(.project(archived.id))
        XCTAssertEqual(workspace.currentProject?.id, archived.id)
        XCTAssertEqual(workspace.displayedScope, .project(archived.id))
    }
}
