// SPDX-License-Identifier: Apache-2.0

// The summary is a navigation target. Only real, individual chats belong
// to the store or may be passed to its deletion and selection paths.

import XCTest
@testable import Conduck

@MainActor
final class CoordinatorLibraryTests: XCTestCase {
    private func chat(_ group: UUID?, age: TimeInterval, id: UUID = UUID()) -> ConversationRecord {
        let stamp = Date(timeIntervalSinceReferenceDate: 700_000_000 - age)
        return ConversationRecord(
            id: id, title: nil, createdAt: stamp, lastActivityAt: stamp, sessionID: id.uuidString,
            backend: "openclaw", titleSnippet: "Check the logs", coordinatorID: group
        )
    }

    func testAgentPreviewShowsFormattedWordsWithoutChangingCodeOrUserMarkup() {
        let reply = "☀️ Sunny, **18°C**. `a ** b` [Details](/private/weather)"
        let preview = ConversationListView.coordinatorPreview(reply, role: .agent)
        XCTAssertEqual(preview, "☀️ Sunny, 18°C. a ** b Details")
        let instruction = "Replace **bold** with `**bold**`"
        XCTAssertEqual(ConversationListView.coordinatorPreview(instruction, role: .user), instruction)
    }

    func testDisclosureKeepsOldTasksUnderTheNewestSectionAndDoesNotRedirectDelete() {
        let main = ConversationRecord.coordinatorHomeID
        let separateTopic = UUID()
        let today = chat(main, age: 0)
        let ordinary = chat(nil, age: 60, id: main)
        let other = chat(separateTopic, age: 1_800)
        let older = chat(main, age: 10 * 86_400)
        let source = [today, ordinary, other, older]
        let compact = ConversationLibraryRow.rows(source, groupTopics: true, expanded: [])
        XCTAssertEqual(compact.map(\.id), [.topic(main), .chat(ordinary.id), .topic(separateTopic)])
        XCTAssertEqual(compact.compactMap(\.deletableChat), [ordinary])
        let expanded = ConversationLibraryRow.rows(source, groupTopics: true, expanded: [main])
        XCTAssertEqual(expanded.map(\.id), [
            .topic(main), .chat(today.id), .chat(older.id), .chat(ordinary.id), .topic(separateTopic)
        ])
        XCTAssertEqual(expanded[2].sectionDate, today.lastActivityAt)
        XCTAssertEqual(expanded[2].deletableChat, older)
        XCTAssertNil(expanded[0].deletableChat)
        XCTAssertNil(expanded[4].deletableChat)
        // Search and devices without a Coordinator selection expose every
        // real hit, even when the most recent task itself did not match.
        let hits = ConversationLibraryRow.rows([ordinary, older], groupTopics: false, expanded: [main])
        XCTAssertEqual(hits.compactMap(\.deletableChat), [ordinary, older])
        XCTAssertEqual(hits.map(\.sectionDate), [ordinary.lastActivityAt, older.lastActivityAt])
    }

    func testAReplyInOneTaskDoesNotHideAnotherTasksUnacknowledgedFailure() {
        let group = UUID()
        let newest = chat(group, age: 0)
        let older = chat(group, age: 120)
        let failed = chat(group, age: 180)
        for acknowledged in [false, true] {
            let topic = ConversationLibraryRow.representative(latest: newest, tasks: [newest, older, failed]) { chat in
                if chat.id == failed.id {
                    return .init(activity: .failed, hasUnseenReply: false, failureAcknowledged: acknowledged)
                }
                if chat.id == older.id {
                    return .init(activity: .answeredUnseen, hasUnseenReply: true)
                }
                return .init(activity: .idle, hasUnseenReply: false)
            }
            XCTAssertEqual(topic.chat, acknowledged ? older : failed)
            XCTAssertTrue(topic.unseen)
        }
    }
}
