import Foundation
import XCTest
@testable import TermBridgeControlCenter

final class FleetEventStoreTests: XCTestCase {
    private func makeAgent(
        id: String,
        workspace: String = "termbridge",
        pane: String = "w1:p1",
        status: String,
        preview: String? = "working",
        statusChangedAt: TimeInterval = 1_700_000_000_000
    ) -> AgentRecord {
        AgentRecord(
            sessionId: id,
            source: "herdr",
            name: workspace,
            workspace: workspace,
            paneId: pane,
            agent: "agy",
            status: status,
            preview: preview,
            lastSeenAt: statusChangedAt,
            statusChangedAt: statusChangedAt,
            present: true
        )
    }

    @MainActor
    func testColdStartBaselineIsSilentAndCompletionDebouncesAndExpiresBanner() {
        let store = FleetEventStore(
            stalledThresholdMinutes: 10,
            completionDebounceSeconds: 1.5,
            completedBannerTTL: 45,
            completedRetentionTTL: 1800,
            userDefaults: nil
        )
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Initial snapshot with an already-done session must NOT spam events.
        store.ingestSnapshot(
            hostKey: "host-a",
            hostName: "homemini",
            profile: nil,
            hostID: "mac-remote",
            isLocal: false,
            records: [
                makeAgent(id: "herdr:w1:p1", status: "done", preview: "old done"),
                makeAgent(id: "herdr:w1:p2", workspace: "canvas-three-gpu", pane: "w2E:p19", status: "working", preview: "compiling"),
            ],
            now: t0
        )
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertNil(store.bannerEvent)

        // Transition w2E:p19 working -> done at t0 + 3s (pending debounce, not yet emitted).
        let t1 = t0.addingTimeInterval(3)
        store.ingestSnapshot(
            hostKey: "host-a",
            hostName: "homemini",
            profile: nil,
            hostID: "mac-remote",
            isLocal: false,
            records: [
                makeAgent(id: "herdr:w1:p1", status: "done", preview: "old done"),
                makeAgent(id: "herdr:w1:p2", workspace: "canvas-three-gpu", pane: "w2E:p19", status: "done", preview: "构建与公证已完成"),
            ],
            now: t1
        )
        XCTAssertTrue(store.events.isEmpty, "Completion must wait 1.5s debounce before firing")

        // Confirm at t1 + 2s -> completed event fires with 45s banner TTL.
        let t2 = t1.addingTimeInterval(2)
        store.tick(now: t2)
        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(store.events[0].kind, .completed)
        XCTAssertEqual(store.events[0].hostName, "homemini")
        XCTAssertEqual(store.events[0].displayTarget, "canvas-three-gpu (w2E:p19)")
        XCTAssertEqual(store.bannerEvent?.id, store.events[0].id)

        // After 46s, banner auto-expires while event remains in Events tab (30m retention).
        store.tick(now: t2.addingTimeInterval(46))
        XCTAssertNil(store.bannerEvent)
        XCTAssertEqual(store.events.count, 1)

        // After 31m, completed event expires from retention pool.
        store.tick(now: t2.addingTimeInterval(31 * 60))
        XCTAssertTrue(store.events.isEmpty)
    }

    @MainActor
    func testAntiFlapPreventsFalseCompletionWhenReturningToWorkingQuickly() {
        let store = FleetEventStore(stalledThresholdMinutes: 10, completionDebounceSeconds: 1.5, userDefaults: nil)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        store.ingestSnapshot(hostKey: "local", hostName: "本机", profile: nil, hostID: "mac-local", isLocal: true, records: [
            makeAgent(id: "herdr:w1:p1", status: "working", preview: "step 1")
        ], now: t0)

        // Brief flap to done
        store.ingestSnapshot(hostKey: "local", hostName: "本机", profile: nil, hostID: "mac-local", isLocal: true, records: [
            makeAgent(id: "herdr:w1:p1", status: "done", preview: "step 1")
        ], now: t0.addingTimeInterval(2))

        // Immediately back to working within 1s -> must cancel pending completion
        store.ingestSnapshot(hostKey: "local", hostName: "本机", profile: nil, hostID: "mac-local", isLocal: true, records: [
            makeAgent(id: "herdr:w1:p1", status: "working", preview: "step 2")
        ], now: t0.addingTimeInterval(3))

        store.tick(now: t0.addingTimeInterval(10))
        XCTAssertTrue(store.events.isEmpty)
    }

    @MainActor
    func testStalledTimeoutAndAttentionEscalationAutoResolveOnRecovery() {
        let store = FleetEventStore(
            stalledThresholdMinutes: 10,
            attentionEscalationSeconds: 120,
            userDefaults: nil
        )
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        store.ingestSnapshot(hostKey: "local", hostName: "本机", profile: nil, hostID: "mac-local", isLocal: true, records: [
            makeAgent(id: "herdr:w1:p1", workspace: "termbridge", pane: "w1:p1", status: "working", preview: "Compiling..."),
            makeAgent(id: "herdr:w1:p2", workspace: "ios-app", pane: "w1:p2", status: "working", preview: "Running"),
        ], now: t0)

        // Trigger attention on w1:p2 at t0 + 10s
        store.ingestSnapshot(hostKey: "local", hostName: "本机", profile: nil, hostID: "mac-local", isLocal: true, records: [
            makeAgent(id: "herdr:w1:p1", workspace: "termbridge", pane: "w1:p1", status: "working", preview: "Compiling..."),
            makeAgent(id: "herdr:w1:p2", workspace: "ios-app", pane: "w1:p2", status: "approval", preview: "Allow git push?"),
        ], now: t0.addingTimeInterval(10))

        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(store.events[0].kind, .attention)
        XCTAssertFalse(store.events[0].escalatedAttention)
        XCTAssertEqual(store.actionableCount, 1)

        // At t0 + 150s (> 2m unanswered), attention escalates to "确认超时"
        store.tick(now: t0.addingTimeInterval(150))
        XCTAssertTrue(store.events.first(where: { $0.sessionId == "herdr:w1:p2" })?.escalatedAttention == true)
        XCTAssertEqual(store.events.first(where: { $0.sessionId == "herdr:w1:p2" })?.statusLabel, "确认超时")

        // At t0 + 11m, w1:p1 has unchanged working preview -> emits stalled event
        store.tick(now: t0.addingTimeInterval(11 * 60))
        let stalled = store.events.first(where: { $0.sessionId == "herdr:w1:p1" })
        XCTAssertEqual(stalled?.kind, .stalled)
        XCTAssertEqual(stalled?.stalledMinutes, 11)
        XCTAssertEqual(store.actionableCount, 2)

        // Both recover: w1:p1 gets new output, w1:p2 resumes working -> both auto-resolve!
        store.ingestSnapshot(hostKey: "local", hostName: "本机", profile: nil, hostID: "mac-local", isLocal: true, records: [
            makeAgent(id: "herdr:w1:p1", workspace: "termbridge", pane: "w1:p1", status: "working", preview: "Linking finished"),
            makeAgent(id: "herdr:w1:p2", workspace: "ios-app", pane: "w1:p2", status: "working", preview: "Pushing..."),
        ], now: t0.addingTimeInterval(12 * 60))

        XCTAssertEqual(store.actionableCount, 0)
        XCTAssertNil(store.bannerEvent)
    }

    @MainActor
    func testSelfHostDedupeHostOfflineRecoveryAndContextExport() throws {
        let store = FleetEventStore(stalledThresholdMinutes: 10, hostOfflineGraceSeconds: 15, userDefaults: nil)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Local Mac snapshot
        store.ingestSnapshot(
            hostKey: "local",
            hostName: "本机",
            profile: nil,
            hostID: "mac-self-1",
            isLocal: true,
            records: [makeAgent(id: "herdr:w1:p1", workspace: "local-repo", pane: "w1:p1", status: "working", preview: "Editing")],
            localHostID: "mac-self-1",
            now: t0
        )

        // Duplicate remote profile pointing to the SAME localHostID must be deduplicated
        store.ingestSnapshot(
            hostKey: "remote-self",
            hostName: "My MacBook Pro",
            profile: nil,
            hostID: "mac-self-1",
            isLocal: false,
            records: [makeAgent(id: "herdr:w1:p1", workspace: "local-repo", pane: "w1:p1", status: "working", preview: "Editing")],
            localHostID: "mac-self-1",
            now: t0
        )
        XCTAssertEqual(store.hostSnapshots.count, 1)

        // Genuine remote Mac ("homemini")
        store.ingestSnapshot(
            hostKey: "host-mini",
            hostName: "homemini",
            profile: nil,
            hostID: "mac-mini-2",
            isLocal: false,
            records: [makeAgent(id: "herdr:w2:p9", workspace: "canvas-three-gpu", pane: "w2:p9", status: "working", preview: "GPU shader")],
            localHostID: "mac-self-1",
            now: t0
        )
        XCTAssertEqual(store.hostSnapshots.count, 2)

        // Mark homemini disconnected -> grace 15s -> emits hostOffline without wiping baseline
        store.markHostDisconnected(hostKey: "host-mini", hostName: "homemini", profile: nil, hostID: "mac-mini-2", now: t0.addingTimeInterval(5))
        XCTAssertTrue(store.events.isEmpty)
        store.tick(now: t0.addingTimeInterval(22))
        XCTAssertEqual(store.events.first?.kind, .hostOffline)

        // Reconnect with same session -> emits hostOnline, no duplicate historic session spam
        store.ingestSnapshot(
            hostKey: "host-mini",
            hostName: "homemini",
            profile: nil,
            hostID: "mac-mini-2",
            isLocal: false,
            records: [makeAgent(id: "herdr:w2:p9", workspace: "canvas-three-gpu", pane: "w2:p9", status: "working", preview: "GPU shader")],
            localHostID: "mac-self-1",
            now: t0.addingTimeInterval(30)
        )
        XCTAssertEqual(store.events.first?.kind, .hostOnline)

        let (digest, fp) = store.recentEventsDigest(limit: 6, now: t0.addingTimeInterval(31))
        XCTAssertFalse(fp.isEmpty)
        XCTAssertTrue(digest.contains("homemini"))
        XCTAssertTrue(digest.contains("HOST_ONLINE"))

        let json = try XCTUnwrap(store.recentEventsJSONData(limit: 10, now: t0.addingTimeInterval(31)))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(obj["eventCount"] as? Int, 1)

        let otherDigest = store.otherHostsFleetDigest(excludingActiveProfileID: nil)
        XCTAssertTrue(otherDigest.contains("homemini"))
        XCTAssertTrue(otherDigest.contains("canvas-three-gpu"))
    }
}
