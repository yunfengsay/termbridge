import Foundation
import XCTest
@testable import TermBridgeControlCenter

final class ProgramStatusAndLeakTests: XCTestCase {
    private final class DummyListener: TermbridgeClientListener, @unchecked Sendable {
        let onFailed: (() -> Void)?
        init(onFailed: (() -> Void)? = nil) { self.onFailed = onFailed }
        func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
            if case .failed = state { onFailed?() }
        }
        func clientIsReady(_ client: TermbridgeClient) {}
        func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {}
        func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
    }

    func testTermbridgeClientDeallocatesWithoutURLSessionRetainCycle() {
        weak var weakClient: TermbridgeClient?
        let listener = DummyListener()
        autoreleasepool {
            // Port 1 on localhost rejects immediately; verify teardown breaks URLSession -> delegate retain cycle.
            let settings = ConnectionSettings(relayURL: "ws://127.0.0.1:1", hostID: "leak-check", secret: "", tlsFingerprint: "")
            let client = TermbridgeClient(settings: settings, listener: listener)
            weakClient = client
            client.connect()
            client.disconnect()
        }
        // Allow URLSession teardown delegate queue to drain briefly.
        let deadline = Date().addingTimeInterval(2.0)
        while weakClient != nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertNil(weakClient, "TermbridgeClient must deallocate after disconnect without retaining URLSession")
    }

    func testTermbridgeClientDeallocatesAfterConnectionFailure() {
        weak var weakClient: TermbridgeClient?
        let failed = expectation(description: "connection fails against closed loopback port")
        var fulfilled = false
        let listener = DummyListener {
            if !fulfilled {
                fulfilled = true
                failed.fulfill()
            }
        }
        var strongClient: TermbridgeClient?
        autoreleasepool {
            let settings = ConnectionSettings(relayURL: "ws://127.0.0.1:1", hostID: "leak-fail", secret: "", tlsFingerprint: "")
            let client = TermbridgeClient(settings: settings, listener: listener)
            weakClient = client
            strongClient = client
            client.connect()
        }
        wait(for: [failed], timeout: 5.0)
        strongClient = nil
        let deadline = Date().addingTimeInterval(2.0)
        while weakClient != nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertNil(weakClient, "TermbridgeClient must release URLSession and deallocate after transport failure")
    }

    func testOSC7501SessionInfoAndAgentRecordPrioritizationAndBlockedTakeover() throws {
        let info = try XCTUnwrap(SessionInfo(map: [
            "sessionId": .string("sess-7"),
            "command": .string("codex"),
            "cols": .int(120),
            "rows": .int(40),
            "createdAt": .double(1_700_000_000_000),
            "viewers": .int(1),
            "source": .string("pty"),
            "name": .string("codex"),
            "workspace": .string("termbridge"),
            "agent": .string("codex"),
            "status": .string("waiting_approval"),
            "statusKind": .string("permission"),
            "progress": .int(65),
            "statusTitle": .string("Allow pnpm db:migrate?"),
            "statusApp": .string("codex"),
            "cwd": .string(NSHomeDirectory() + "/code/termbridge"),
            "preview": .string("Apply local SQL migration"),
        ]))
        XCTAssertEqual(info.statusKind, "permission")
        XCTAssertEqual(info.progress, 65)
        XCTAssertEqual(info.statusTitle, "Allow pnpm db:migrate?")
        XCTAssertEqual(info.statusApp, "codex")
        XCTAssertTrue(info.needsAttention)

        let working = SessionInfo(
            sessionID: "sess-1", command: "claude", cols: 80, rows: 24,
            createdAtMilliseconds: 1_700_000_000_000, viewers: 0,
            source: "pty", name: "claude", workspace: "termbridge", agent: "claude",
            status: "working", progress: 42, statusTitle: "Running tests", statusApp: "claude",
            cwd: NSHomeDirectory() + "/code/termbridge"
        )
        let records = AgentRecord.remoteRecords([working, info])
        XCTAssertEqual(records.map(\.sessionId), ["sess-7", "sess-1"], "waiting_approval must sort ahead of working")

        let blocked = records[0]
        XCTAssertTrue(blocked.needsAttention)
        XCTAssertEqual(blocked.blockedActionTitle, "Allow pnpm db:migrate?")
        XCTAssertEqual(blocked.blockedKindLabel, "审批")
        XCTAssertEqual(blocked.clampedProgress, 65)
        XCTAssertEqual(blocked.compactPath, "~/code/termbridge")

        let groups = SessionDirectory.groups(records)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].attention, 1)
        XCTAssertEqual(groups[0].working, 1)
        let blockedRow = try XCTUnwrap(groups[0].rows.first { $0.id == "sess-7" })
        XCTAssertEqual(blockedRow.primaryTitle, "Allow pnpm db:migrate?")
        XCTAssertTrue(blockedRow.secondaryLine.contains("等待审批"))
    }

    func testQuietDiagnosticsSuppressesRepeatedOfflineHandshakeChatter() {
        let lock = NSLock()
        var recorded: [String] = []
        let failed = expectation(description: "quiet client fails without spamming diagnostics")
        var fulfilled = false
        let listener = DummyListener {
            if !fulfilled {
                fulfilled = true
                failed.fulfill()
            }
        }
        let settings = ConnectionSettings(relayURL: "ws://127.0.0.1:1", hostID: "offline-host", secret: "", tlsFingerprint: "")
        let client = TermbridgeClient(settings: settings, listener: listener, quietDiagnostics: true, diagnostics: { event, _ in
            lock.withLock { recorded.append(event) }
        })
        client.connect()
        wait(for: [failed], timeout: 5.0)
        client.disconnect()
        let events = lock.withLock { recorded }
        XCTAssertTrue(events.isEmpty, "quietDiagnostics retry must not emit disk log chatter: \(events)")
    }
}
