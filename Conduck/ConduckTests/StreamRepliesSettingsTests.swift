// SPDX-License-Identifier: Apache-2.0

// The transport choice is local. A Mac opting into foreground replies must
// never change how the same person's locked phone delivers a long answer.

import XCTest
@testable import Conduck

@MainActor
final class StreamRepliesSettingsTests: XCTestCase {
    func testStreamingIsLimitedToVisibleChatAndProjectSends() {
        for enabled in [false, true] {
            for active in [false, true] {
                XCTAssertFalse(ConversationDetailViewModel.streamsReply(
                    enabled: enabled, fromPopover: true, active: active))
            }
        }
        XCTAssertFalse(ConversationDetailViewModel.streamsReply(enabled: false, fromPopover: false, active: true))
        XCTAssertFalse(ConversationDetailViewModel.streamsReply(enabled: true, fromPopover: false, active: false))
        XCTAssertTrue(ConversationDetailViewModel.streamsReply(enabled: true, fromPopover: false, active: true))
    }

    #if os(iOS)
    func testChatOverridesCannotTurnOnAudioAndCompleteOnlyWinsEverywhere() {
        let local = SettingsDependencies.inMemory()
        let settings = SettingsManager(dependencies: local)
        let ref = RemoteAgentRef.custom(UUID())
        settings.setStreamReplies(true)
        settings.setStreamRepliesOverride(.alwaysStream, for: ref)
        XCTAssertFalse(settings.carPlayStreamsSpeech(for: ref))
        XCTAssertFalse(settings.watchStartSpeakingEarly)
        XCTAssertFalse(settings.watchStreamReplies)

        settings.watchStreamReplies = true
        settings.carPlayStartSpeakingEarly = true
        XCTAssertTrue(settings.carPlayStreamsSpeech(for: ref))
        XCTAssertFalse(settings.watchStartSpeakingEarly)
        settings.setStreamRepliesOverride(.alwaysComplete, for: ref)
        settings.watchStartSpeakingEarly = true
        settings.setStreamReplies(false)
        let restored = SettingsManager(dependencies: local)
        XCTAssertFalse(restored.carPlayStreamsSpeech(for: ref))
        XCTAssertTrue(restored.carPlayStreamsSpeech(for: .builtin(.hermes)))
        XCTAssertEqual(restored.watchCompleteReplyRefs, [ref.rawString])
        XCTAssertTrue(restored.watchStartSpeakingEarly)
        XCTAssertTrue(restored.watchStreamReplies)
        restored.setStreamRepliesOverride(.useDeviceDefault, for: ref)
        XCTAssertTrue(restored.watchCompleteReplyRefs.isEmpty)
    }

    func testOptedInSendsHaveSeparateStopAndSessionOwners() {
        let first = ConverseTurnHandle(userMessageID: UUID(), startedAt: .now)
        let other = ConverseTurnHandle(userMessageID: UUID(), startedAt: .now)
        XCTAssertTrue(BackgroundRemoteAgent.chatSender(for: nil, enabled: true) === BackgroundRemoteAgent.shared)
        XCTAssertTrue(BackgroundRemoteAgent.chatSender(for: first, enabled: false) === BackgroundRemoteAgent.shared)
        XCTAssertNil(first.cancelForeground)
        let a = BackgroundRemoteAgent.chatSender(for: first, enabled: true)
        let b = BackgroundRemoteAgent.chatSender(for: other, enabled: true)
        defer { a.finishChat(); b.finishChat() }
        XCTAssertFalse(a === b)
        XCTAssertFalse(a === BackgroundRemoteAgent.shared)
        XCTAssertNotNil(first.cancelForeground)
        XCTAssertNotNil(other.cancelForeground)
    }
    #endif

    func testReadingThePlatformDefaultDoesNotWriteIt() {
        let defaults = InMemoryDefaultsStore()
        let settings = SettingsManager(dependencies: .inMemory(defaults: defaults))
        #if os(macOS)
        XCTAssertTrue(settings.streamReplies)
        #else
        XCTAssertFalse(settings.streamReplies)
        #endif
        XCTAssertNil(defaults.object(forKey: SettingsManager.streamRepliesKey))
    }

    func testPreferenceSurvivesRelaunchAndIgnoresAnotherDevicesChoice() async {
        let cloud = InMemoryUbiquitousStore()
        let first = SettingsDependencies.inMemory(ubiquitous: cloud, cloudAvailable: true)
        let second = SettingsDependencies.inMemory(ubiquitous: cloud, cloudAvailable: true)
        let settings = SettingsManager(dependencies: first)
        let initial = settings.streamReplies
        settings.setStreamReplies(!initial)
        XCTAssertEqual(SettingsManager(dependencies: first).streamReplies, !initial)
        XCTAssertEqual(SettingsManager(dependencies: second).streamReplies, initial)
        XCTAssertNil(cloud.object(forKey: SettingsManager.streamRepliesKey))

        cloud.set(initial, forKey: SettingsManager.streamRepliesKey)
        await settings.handleICloudChange(
            KVSChange(reason: .serverChange, changedKeys: [SettingsManager.streamRepliesKey]))
        XCTAssertEqual(settings.streamReplies, !initial)
        settings.setStreamReplies(initial)
        XCTAssertEqual(SettingsManager(dependencies: first).streamReplies, initial)
    }

    func testLocalChangeIsVisibleWhenAnotherWindowReceivesIt() async {
        let settings = SettingsManager(dependencies: .inMemory())
        let desired = !settings.streamReplies
        let changed = XCTNSNotificationExpectation(name: .streamRepliesDidChange)
        changed.handler = { notification in
            guard let source = notification.object as? SettingsManager, source === settings else { return false }
            guard Thread.isMainThread else { XCTFail("Settings changed off the main thread"); return false }
            MainActor.assumeIsolated { XCTAssertEqual(source.streamReplies, desired) }
            return true
        }
        settings.setStreamReplies(desired)
        await fulfillment(of: [changed], timeout: 1)
    }

    func testOverridesStayWithOneGatewayOnOneDeviceAndInheritOnReset() async {
        let cloud = InMemoryUbiquitousStore()
        let first = SettingsDependencies.inMemory(ubiquitous: cloud, cloudAvailable: true)
        let other = SettingsManager(dependencies: .inMemory(ubiquitous: cloud, cloudAvailable: true))
        let settings = SettingsManager(dependencies: first)
        let a = RemoteAgentRef.custom(UUID())
        let b = RemoteAgentRef.custom(UUID())
        let builtIn = RemoteAgentRef.builtin(.openclaw)
        settings.setStreamReplies(false)
        settings.setStreamRepliesOverride(.alwaysStream, for: a)
        settings.setStreamRepliesOverride(.alwaysComplete, for: b)
        XCTAssertTrue(settings.streamReplies(for: a))
        XCTAssertFalse(settings.streamReplies(for: builtIn))

        settings.setStreamReplies(true)
        let reopened = SettingsManager(dependencies: first)
        XCTAssertTrue(reopened.streamReplies(for: builtIn))
        XCTAssertTrue(reopened.streamReplies(for: a))
        XCTAssertFalse(reopened.streamReplies(for: b))
        XCTAssertEqual(other.streamRepliesOverride(for: a), .useDeviceDefault)
        let key = SettingsManager.streamOverridePrefix + a.rawString
        XCTAssertNil(cloud.object(forKey: key))
        cloud.set(StreamRepliesOverride.alwaysComplete.rawValue, forKey: key)
        await reopened.handleICloudChange(KVSChange(reason: .serverChange, changedKeys: [key]))
        XCTAssertTrue(reopened.streamReplies(for: a))
        reopened.setStreamRepliesOverride(.useDeviceDefault, for: a)
        XCTAssertNil(first.defaults.object(forKey: key))
        reopened.setStreamReplies(false)
        XCTAssertFalse(reopened.streamReplies(for: a))
    }

    func testForgetDoesNotLeaveAChoiceForAReusedGateway() async {
        let settings = SettingsManager(dependencies: .inMemory())
        let custom = UUID()
        settings.setStreamRepliesOverride(.alwaysStream, for: .custom(custom))
        settings.setStreamRepliesOverride(.alwaysComplete, for: .builtin(.hermes))
        await settings.deleteCustomGateway(id: custom)
        XCTAssertEqual(settings.streamRepliesOverride(for: .custom(custom)), .useDeviceDefault)
        XCTAssertEqual(settings.streamRepliesOverride(for: .builtin(.hermes)), .alwaysComplete)
        await settings.clearAuxiliaryRemoteAgentSlots(for: .builtin(.hermes))
        XCTAssertEqual(settings.streamRepliesOverride(for: .builtin(.hermes)), .useDeviceDefault)
    }

    func testManualRecoveryOverridesOnlyTheRefusedOrInterruptedStream() {
        func failed(_ error: AppError) -> MessageRecord {
            MessageRecord(id: UUID(), role: "user", text: "Question", createdAt: .now,
                          sourceDevice: "phone", status: "failed", failureCode: error.errorCode)
        }
        let settings = SettingsManager(dependencies: .inMemory())
        let ref = RemoteAgentRef.custom(UUID())
        settings.setStreamRepliesOverride(.alwaysStream, for: ref)
        func shouldStream(_ message: MessageRecord?) -> Bool {
            ConversationDetailViewModel.streamsReply(enabled: settings.streamReplies(for: ref),
                fromPopover: false, active: true, retrying: message)
        }
        XCTAssertFalse(shouldStream(failed(.remoteAgentStreamingUnsupported)))
        XCTAssertFalse(shouldStream(failed(.remoteAgentStreamInterrupted)))
        XCTAssertTrue(shouldStream(failed(.remoteAgentTimeout)))
        XCTAssertTrue(shouldStream(nil))
        XCTAssertEqual(settings.streamRepliesOverride(for: ref), .alwaysStream)
    }
}
