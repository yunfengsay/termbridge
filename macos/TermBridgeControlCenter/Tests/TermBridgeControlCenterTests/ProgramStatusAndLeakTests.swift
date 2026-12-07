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

    private final class MockRelayWebSocket: RelayWebSocket, @unchecked Sendable {
        private let lock = NSLock()
        private var _state: URLSessionTask.State = .suspended
        private var receiveHandlers: [@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void] = []
        private var sendHandlers: [@Sendable (Error?) -> Void] = []
        private var cancelCount = 0

        var state: URLSessionTask.State { lock.withLock { _state } }
        var totalCancels: Int { lock.withLock { cancelCount } }

        func resume() {
            lock.withLock { _state = .running }
        }

        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            lock.withLock {
                _state = .canceling
                cancelCount += 1
            }
        }

        func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
            lock.withLock { receiveHandlers.append(completionHandler) }
        }

        func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
            lock.withLock { sendHandlers.append(completionHandler) }
        }

        func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
            pongReceiveHandler(nil)
        }

        func deliverReceive(_ result: Result<URLSessionWebSocketTask.Message, Error>) {
            let handler: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? = lock.withLock {
                guard !receiveHandlers.isEmpty else { return nil }
                return receiveHandlers.removeFirst()
            }
            handler?(result)
        }

        func deliverPendingSends(_ error: Error?) {
            let handlers: [@Sendable (Error?) -> Void] = lock.withLock {
                let pending = sendHandlers
                sendHandlers.removeAll()
                return pending
            }
            for handler in handlers { handler(error) }
        }
    }

    func testConcurrentDisconnectAndReceiveFailureNeverResurrectsPingTimerOrDoubleFails() {
        let urlSessionQueue = DispatchQueue(label: "com.termbridge.test.urlsession", attributes: .concurrent)
        let clientQueue = DispatchQueue(label: "com.termbridge.test.main", attributes: .concurrent)
        let posix57 = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN))

        for iteration in 0..<500 {
            weak var weakClient: TermbridgeClient?
            let stateLock = NSLock()
            var failedCount = 0
            var disconnectedRequested = false

            final class CountingListener: TermbridgeClientListener, @unchecked Sendable {
                let onFail: () -> Void
                init(onFail: @escaping () -> Void) { self.onFail = onFail }
                func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
                    if case .failed = state { onFail() }
                }
                func clientIsReady(_ client: TermbridgeClient) {}
                func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {}
                func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
            }

            let listener = CountingListener {
                stateLock.withLock { failedCount += 1 }
            }

            autoreleasepool {
                let settings = ConnectionSettings(relayURL: "wss://example.test:8001", hostID: "race-\(iteration)", secret: "s", tlsFingerprint: "")
                let client = TermbridgeClient(settings: settings, listener: listener, diagnostics: { event, _ in
                    if event == "connection.disconnect_requested" {
                        stateLock.withLock { disconnectedRequested = true }
                    }
                })
                weakClient = client
                let mock = MockRelayWebSocket()
                client.connectForTesting(task: mock)
                _ = client.sendControl(["t": .string("session_list")])

                // Synchronize 3 concurrent racing threads at the exact crash window:
                // disconnect() vs receiveNext(.failure(ENOTCONN)) vs send(.failure(ENOTCONN)).
                let ready = DispatchGroup()
                let go = DispatchSemaphore(value: 0)
                let done = DispatchGroup()

                for _ in 0..<3 { ready.enter(); done.enter() }

                urlSessionQueue.async {
                    ready.leave()
                    go.wait()
                    mock.deliverReceive(.failure(posix57))
                    done.leave()
                }
                urlSessionQueue.async {
                    ready.leave()
                    go.wait()
                    mock.deliverPendingSends(posix57)
                    _ = client.transportError
                    done.leave()
                }
                clientQueue.async {
                    ready.leave()
                    go.wait()
                    client.disconnect()
                    done.leave()
                }

                ready.wait()
                for _ in 0..<3 { go.signal() }
                done.wait()
            }

            // Drain main queue callbacks emitted during this iteration.
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))

            let (fails, didDisconnect) = stateLock.withLock { (failedCount, disconnectedRequested) }
            XCTAssertLessThanOrEqual(fails, 1, "iteration \(iteration): fail() must never emit .failed more than once")
            if didDisconnect {
                XCTAssertEqual(fails, 0, "iteration \(iteration): disconnect() winning lock must suppress .failed")
            }
            XCTAssertNil(weakClient, "iteration \(iteration): client must deallocate cleanly without leaking pingTimer")
        }
    }

    func testServerRejectedErrorRacingBackgroundReceiveEOFNeverCrashes() throws {
        // Reproduces the exact production sequence: server sends `error` ("Host not connected")
        // while closing the socket; main thread handles `error` -> disconnect() right as the
        // background receive callback sees POSIX 57 ENOTCONN -> fail(_:).
        let errorFrame = try FrameCodec.control([
            "t": .string("error"),
            "message": .string("Host target-host is not connected"),
        ])
        let bgQueue = DispatchQueue(label: "com.termbridge.test.server-reject", attributes: .concurrent)
        let posix57 = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN))

        for iteration in 0..<300 {
            weak var weakClient: TermbridgeClient?
            let finished = expectation(description: "server_rejected race \(iteration)")
            let doneGroup = DispatchGroup()

            final class RejectListener: TermbridgeClientListener, @unchecked Sendable {
                let onControl: (TermbridgeClient, ControlMessage) -> Void
                init(onControl: @escaping (TermbridgeClient, ControlMessage) -> Void) { self.onControl = onControl }
                func client(_ client: TermbridgeClient, changedState state: ConnectionState) {}
                func clientIsReady(_ client: TermbridgeClient) {}
                func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
                    onControl(client, message)
                }
                func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
            }

            let listener = RejectListener { client, message in
                if message.type == "error" {
                    client.disconnect()
                    finished.fulfill()
                }
            }

            autoreleasepool {
                let settings = ConnectionSettings(relayURL: "wss://example.test:8001", hostID: "reject-\(iteration)", secret: "s", tlsFingerprint: "")
                let client = TermbridgeClient(settings: settings, listener: listener, quietDiagnostics: true)
                weakClient = client
                let mock = MockRelayWebSocket()
                client.connectForTesting(task: mock)

                doneGroup.enter()
                bgQueue.async {
                    // Frame 1: server_rejected error -> dispatches receivedControl to main & re-arms receiveNext
                    mock.deliverReceive(.success(.data(errorFrame)))
                    // Frame 2: immediate TCP close / ENOTCONN racing main thread's disconnect()
                    mock.deliverReceive(.failure(posix57))
                    doneGroup.leave()
                }
                wait(for: [finished], timeout: 2.0)
                doneGroup.wait()
            }

            let deadline = Date().addingTimeInterval(1.0)
            while weakClient != nil && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertNil(weakClient, "iteration \(iteration): client must deallocate cleanly after server_rejected race")
        }
    }

    func testConcurrentConnectAndDisconnectStressNeverCrashesOrLeaks() {
        let queueA = DispatchQueue(label: "com.termbridge.test.connA", attributes: .concurrent)
        let queueB = DispatchQueue(label: "com.termbridge.test.connB", attributes: .concurrent)

        for iteration in 0..<50 {
            weak var weakClient: TermbridgeClient?
            let listener = DummyListener()
            autoreleasepool {
                let settings = ConnectionSettings(relayURL: "ws://127.0.0.1:1", hostID: "stress-\(iteration)", secret: "", tlsFingerprint: "")
                let client = TermbridgeClient(settings: settings, listener: listener, quietDiagnostics: true)
                weakClient = client
                let group = DispatchGroup()
                group.enter(); group.enter()
                queueA.async { client.connect(); group.leave() }
                queueB.async { client.disconnect(); group.leave() }
                group.wait()
                client.disconnect()
            }
            let deadline = Date().addingTimeInterval(2.0)
            while weakClient != nil && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            XCTAssertNil(weakClient, "iteration \(iteration): client must release URLSession & pingTimer cleanly")
        }
    }
}
