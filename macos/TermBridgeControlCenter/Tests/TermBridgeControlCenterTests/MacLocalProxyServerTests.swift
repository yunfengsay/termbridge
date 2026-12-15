import Foundation
import Network
import WebKit
import XCTest
@testable import TermBridgeControlCenter

final class MacLocalProxyServerTests: XCTestCase {
    func testPolicyInterceptsLocalAndPrivateURLs() {
        XCTAssertTrue(MacRemoteBrowserPolicy.shouldIntercept(URL(string: "http://127.0.0.1:8765")!))
        XCTAssertTrue(MacRemoteBrowserPolicy.shouldIntercept(URL(string: "http://localhost:3000/app")!))
        XCTAssertTrue(MacRemoteBrowserPolicy.shouldIntercept(URL(string: "http://0.0.0.0:5173")!))
        XCTAssertTrue(MacRemoteBrowserPolicy.shouldIntercept(URL(string: "http://192.168.0.177/stream")!))
        XCTAssertTrue(MacRemoteBrowserPolicy.shouldIntercept(URL(string: "http://mac-mini.local:8765")!))
        XCTAssertFalse(MacRemoteBrowserPolicy.shouldIntercept(URL(string: "https://github.com/yunfengsay/termbridge")!))
        XCTAssertEqual(MacRemoteBrowserPolicy.normalizeEntryURL("http://0.0.0.0:8765/live")?.absoluteString, "http://127.0.0.1:8765/live")
        XCTAssertEqual(MacRemoteBrowserPolicy.normalizeEntryURL("127.0.0.1:8765")?.absoluteString, "http://127.0.0.1:8765")

        // Verify loopback-to-proxyable subdomain round-trip (prevents Network.framework loopback proxy bypass)
        let raw127 = URL(string: "http://127.0.0.1:8765/api/state?q=1")!
        let proxied127 = MacRemoteBrowserPolicy.toWebViewProxyableURL(raw127)
        XCTAssertEqual(proxied127.absoluteString, "http://127-0-0-1.loopback.localhost:8765/api/state?q=1")
        XCTAssertEqual(MacRemoteBrowserPolicy.toDisplayURL(proxied127), raw127)
        XCTAssertEqual(MacRemoteBrowserPolicy.unwrapLoopbackProxyHost("127-0-0-1.loopback.localhost")?.upstreamHost, "127.0.0.1")

        let rawLocal = URL(string: "http://localhost:3000/app")!
        let proxiedLocal = MacRemoteBrowserPolicy.toWebViewProxyableURL(rawLocal)
        XCTAssertEqual(proxiedLocal.absoluteString, "http://host.loopback.localhost:3000/app")
        XCTAssertEqual(MacRemoteBrowserPolicy.toDisplayURL(proxiedLocal), rawLocal)
        XCTAssertEqual(MacRemoteBrowserPolicy.unwrapLoopbackProxyHost("host.loopback.localhost")?.hostHeaderHost, "localhost")
    }

    func testSocks5WithAuthAndHttpProxyRoundTrip() throws {
        // Start a minimal loopback TCP HTTP echo server on an ephemeral port.
        let upstreamQueue = DispatchQueue(label: "test.upstream")
        let upstreamListener = try NWListener(using: .tcp, on: .any)
        let upstreamReady = DispatchSemaphore(value: 0)
        upstreamListener.stateUpdateHandler = { state in
            if case .ready = state { upstreamReady.signal() }
        }
        upstreamListener.newConnectionHandler = { conn in
            conn.start(queue: upstreamQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\npong".utf8)
                conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        upstreamListener.start(queue: upstreamQueue)
        XCTAssertEqual(upstreamReady.wait(timeout: .now() + 5), .success)
        let upstreamPort = Int(upstreamListener.port!.rawValue)
        defer { upstreamListener.cancel() }

        final class MockTransport: MacProxyTunnelTransport, @unchecked Sendable {
            weak var server: MacLocalProxyServer?
            private let lock = NSLock()
            private var conns: [String: NWConnection] = [:]
            private let q = DispatchQueue(label: "test.mock-transport")

            func sendTunnelOpen(id: String, host: String, port: Int) -> Bool {
                guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return false }
                let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
                lock.withLock { conns[id] = conn }
                conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.server?.onTunnelOpened(id: id)
                        self.pump(id: id, conn: conn)
                    case .failed(let err):
                        self.server?.onTunnelClosed(id: id, reason: err.localizedDescription)
                    default:
                        break
                    }
                }
                conn.start(queue: q)
                return true
            }

            private func pump(id: String, conn: NWConnection) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
                    guard let self else { return }
                    if let data, !data.isEmpty {
                        self.server?.onTunnelData(id: id, base64Data: data.base64EncodedString())
                    }
                    if isComplete || error != nil {
                        self.server?.onTunnelClosed(id: id, reason: nil)
                        self.lock.withLock { _ = self.conns.removeValue(forKey: id) }
                        return
                    }
                    self.pump(id: id, conn: conn)
                }
            }

            func sendTunnelData(id: String, base64Data: String) -> Bool {
                guard let data = Data(base64Encoded: base64Data),
                      let conn = lock.withLock({ conns[id] }) else { return false }
                conn.send(content: data, completion: .contentProcessed { _ in })
                return true
            }

            func sendTunnelAck(id: String, bytes: Int) -> Bool { true }

            func sendTunnelClose(id: String, reason: String?) -> Bool {
                lock.withLock { conns.removeValue(forKey: id) }?.cancel()
                return true
            }
        }

        let transport = MockTransport()
        let proxy = try MacLocalProxyServer(transport: transport, requireSocksAuth: true)
        transport.server = proxy
        defer { proxy.close() }

        // Test SOCKS5 with username/password authentication
        let exp = expectation(description: "SOCKS5 response")
        let clientQ = DispatchQueue(label: "test.client")
        let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: proxy.port)!, using: .tcp)
        var collected = Data()

        conn.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            // Greeting: version 5, 1 method (0x02 username/password)
            conn.send(content: Data([0x05, 0x01, 0x02]), completion: .contentProcessed { _ in
                conn.receive(minimumIncompleteLength: 2, maximumLength: 2) { data, _, _, _ in
                    XCTAssertEqual(data, Data([0x05, 0x02]))
                    let u = Data(proxy.authUsername.utf8), p = Data(proxy.authPassword.utf8)
                    var auth = Data([0x01, UInt8(u.count)]); auth.append(u); auth.append(UInt8(p.count)); auth.append(p)
                    conn.send(content: auth, completion: .contentProcessed { _ in
                        conn.receive(minimumIncompleteLength: 2, maximumLength: 2) { data, _, _, _ in
                            XCTAssertEqual(data, Data([0x01, 0x00]))
                            let req = Data([0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, UInt8(upstreamPort >> 8), UInt8(upstreamPort & 0xFF)])
                            conn.send(content: req, completion: .contentProcessed { _ in
                                conn.receive(minimumIncompleteLength: 10, maximumLength: 10) { data, _, _, _ in
                                    XCTAssertEqual(data?.prefix(2), Data([0x05, 0x00]))
                                    conn.send(content: Data("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8), completion: .contentProcessed { _ in
                                        func readMore() {
                                            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { chunk, _, done, _ in
                                                if let chunk { collected.append(chunk) }
                                                if done || String(data: collected, encoding: .utf8)?.hasSuffix("pong") == true {
                                                    exp.fulfill()
                                                } else {
                                                    readMore()
                                                }
                                            }
                                        }
                                        readMore()
                                    })
                                }
                            })
                        }
                    })
                }
            })
        }
        conn.start(queue: clientQ)
        wait(for: [exp], timeout: 5)
        conn.cancel()
        XCTAssertTrue(String(data: collected, encoding: .utf8)?.hasSuffix("\r\n\r\npong") == true)
    }

    @MainActor
    func testWKWebViewLoopbackURLRoutesThroughSocks5ProxyWithoutBypass() async throws {
        guard #available(macOS 14.0, *) else { return }

        let seenLock = NSLock()
        var seenUpstreamHosts: [String] = []
        var seenHostHeaders: [String] = []

        let upstreamQueue = DispatchQueue(label: "test.wk-upstream")
        let upstreamListener = try NWListener(using: .tcp, on: .any)
        let upstreamReady = DispatchSemaphore(value: 0)
        upstreamListener.stateUpdateHandler = { state in
            if case .ready = state { upstreamReady.signal() }
        }
        upstreamListener.newConnectionHandler = { conn in
            conn.start(queue: upstreamQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                if let data, let req = String(data: data, encoding: .isoLatin1) {
                    for line in req.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("host:") {
                        let val = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        seenLock.withLock { seenHostHeaders.append(val) }
                    }
                }
                let body = "<html><body><div id='ok'>PROXIED_OK</div></body></html>"
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        upstreamListener.start(queue: upstreamQueue)
        XCTAssertEqual(upstreamReady.wait(timeout: .now() + 5), .success)
        let upstreamPort = Int(upstreamListener.port!.rawValue)
        defer { upstreamListener.cancel() }

        // Bind upstream strictly on 127.0.0.1:<upstreamPort>, while WKWebView navigates to
        // a DIFFERENT fake port (e.g. 59999) that does NOT exist locally — proving the load
        // ONLY succeeds because WKWebView routed through MacLocalProxyServer -> MockTransport!
        final class RemappingTransport: MacProxyTunnelTransport, @unchecked Sendable {
            weak var server: MacLocalProxyServer?
            let realPort: Int
            let recordHost: (String) -> Void
            private let lock = NSLock()
            private var conns: [String: NWConnection] = [:]
            private let q = DispatchQueue(label: "test.remap-transport")

            init(realPort: Int, recordHost: @escaping (String) -> Void) {
                self.realPort = realPort
                self.recordHost = recordHost
            }

            func sendTunnelOpen(id: String, host: String, port: Int) -> Bool {
                recordHost("\(host):\(port)")
                guard let nwPort = NWEndpoint.Port(rawValue: UInt16(realPort)) else { return false }
                let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
                lock.withLock { conns[id] = conn }
                conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.server?.onTunnelOpened(id: id)
                        self.pump(id: id, conn: conn)
                    case .failed(let err):
                        self.server?.onTunnelClosed(id: id, reason: err.localizedDescription)
                    default:
                        break
                    }
                }
                conn.start(queue: q)
                return true
            }

            private func pump(id: String, conn: NWConnection) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
                    guard let self else { return }
                    if let data, !data.isEmpty {
                        self.server?.onTunnelData(id: id, base64Data: data.base64EncodedString())
                    }
                    if isComplete || error != nil {
                        self.server?.onTunnelClosed(id: id, reason: nil)
                        self.lock.withLock { _ = self.conns.removeValue(forKey: id) }
                        return
                    }
                    self.pump(id: id, conn: conn)
                }
            }

            func sendTunnelData(id: String, base64Data: String) -> Bool {
                guard let data = Data(base64Encoded: base64Data),
                      let conn = lock.withLock({ conns[id] }) else { return false }
                conn.send(content: data, completion: .contentProcessed { _ in })
                return true
            }

            func sendTunnelAck(id: String, bytes: Int) -> Bool { true }

            func sendTunnelClose(id: String, reason: String?) -> Bool {
                lock.withLock { conns.removeValue(forKey: id) }?.cancel()
                return true
            }
        }

        let transport = RemappingTransport(realPort: upstreamPort) { h in
            seenLock.withLock { seenUpstreamHosts.append(h) }
        }
        let proxy = try MacLocalProxyServer(transport: transport, requireSocksAuth: true)
        transport.server = proxy
        defer { proxy.close() }

        let config = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        var proxyCfg = ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: proxy.port)!))
        proxyCfg.applyCredential(username: proxy.authUsername, password: proxy.authPassword)
        proxyCfg.allowFailover = false
        proxyCfg.excludedDomains = []
        store.proxyConfigurations = [proxyCfg]
        config.websiteDataStore = store

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), configuration: config)
        final class NavWaiter: NSObject, WKNavigationDelegate {
            var cont: CheckedContinuation<Void, Error>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                cont?.resume(); cont = nil
            }
            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
                cont?.resume(throwing: error); cont = nil
            }
        }
        let waiter = NavWaiter()
        webView.navigationDelegate = waiter

        let fakeRemoteURL = URL(string: "http://127.0.0.1:59999/")!
        let proxyableURL = MacRemoteBrowserPolicy.toWebViewProxyableURL(fakeRemoteURL)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            waiter.cont = cont
            webView.load(URLRequest(url: proxyableURL))
        }

        let domText = try await webView.evaluateJavaScript("document.getElementById('ok')?.textContent") as? String
        XCTAssertEqual(domText, "PROXIED_OK")
        XCTAssertEqual(MacRemoteBrowserPolicy.toDisplayURL(webView.url!), fakeRemoteURL)
        XCTAssertTrue(seenLock.withLock { seenUpstreamHosts.contains("127.0.0.1:59999") })
        XCTAssertTrue(seenLock.withLock { seenHostHeaders.contains("127.0.0.1:59999") })
    }

    /// Simulates Python ThreadingHTTPServer (HTTP/1.0 + Connection: close without Content-Length)
    /// where `onTunnelData` is immediately followed back-to-back by `onTunnelClosed` on the same
    /// thread/tick. Verifies 20 concurrent SOCKS5 clients receive 100% of bytes and clean TCP EOF
    /// (zero RST / truncation).
    func testHttp10ImmediateCloseConcurrentResourcesReceiveFullBytesAndCleanEOF() throws {
        final class BurstHttp10Transport: MacProxyTunnelTransport, @unchecked Sendable {
            weak var server: MacLocalProxyServer?
            private let lock = NSLock()
            private var requests: [String: Data] = [:]
            private var responded: Set<String> = []
            private let q = DispatchQueue(label: "test.http10-burst")

            static func expectedBody(for index: Int) -> Data {
                // Large multi-chunk body (~140 KiB) so Network.framework must flush multiple kernel buffers
                // before delivering the trailing FIN.
                let prefix = "/* START-\(index) */\n"
                let filler = String(repeating: "0123456789abcdef", count: 8192 + index * 37)
                let suffix = "\n/* END-\(index) */"
                return Data((prefix + filler + suffix).utf8)
            }

            func sendTunnelOpen(id: String, host: String, port: Int) -> Bool {
                q.async { [weak self] in
                    self?.server?.onTunnelOpened(id: id)
                }
                return true
            }

            func sendTunnelData(id: String, base64Data: String) -> Bool {
                guard let chunk = Data(base64Encoded: base64Data) else { return false }
                q.async { [weak self] in
                    guard let self else { return }
                    let fullRequest: Data = self.lock.withLock {
                        var buf = self.requests[id] ?? Data()
                        buf.append(chunk)
                        self.requests[id] = buf
                        return buf
                    }
                    guard fullRequest.range(of: Data("\r\n\r\n".utf8)) != nil else { return }
                    let shouldRespond = self.lock.withLock { self.responded.insert(id).inserted }
                    guard shouldRespond else { return }

                    let reqText = String(data: fullRequest, encoding: .isoLatin1) ?? ""
                    let idx: Int = {
                        guard let range = reqText.range(of: "/asset-"),
                              let end = reqText[range.upperBound...].firstIndex(of: ".") else { return 0 }
                        return Int(reqText[range.upperBound..<end]) ?? 0
                    }()
                    let body = Self.expectedBody(for: idx)
                    // Deliberately omit Content-Length (pure HTTP/1.0 EOF framing) + Connection: close.
                    var response = Data("HTTP/1.0 200 OK\r\nConnection: close\r\nContent-Type: application/javascript\r\n\r\n".utf8)
                    response.append(body)

                    // Emit chunks back-to-back and call onTunnelClosed immediately on the exact same tick!
                    var offset = 0
                    while offset < response.count {
                        let end = min(response.count, offset + 32 * 1024)
                        let slice = response.subdata(in: offset..<end)
                        self.server?.onTunnelData(id: id, base64Data: slice.base64EncodedString())
                        offset = end
                    }
                    self.server?.onTunnelClosed(id: id, reason: nil)
                }
                return true
            }

            func sendTunnelAck(id: String, bytes: Int) -> Bool { true }
            func sendTunnelClose(id: String, reason: String?) -> Bool { true }
        }

        let transport = BurstHttp10Transport()
        let proxy = try MacLocalProxyServer(transport: transport, requireSocksAuth: false, remoteCloseDrainTimeout: 1.0)
        transport.server = proxy
        defer { proxy.close() }

        let totalRequests = 20
        let group = DispatchGroup()
        let resultLock = NSLock()
        var failures: [String] = []
        let clientQ = DispatchQueue(label: "test.http10-clients", attributes: .concurrent)

        for idx in 0..<totalRequests {
            group.enter()
            let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: proxy.port)!, using: .tcp)
            var collected = Data()
            var finished = false

            func finish(_ failure: String?) {
                guard !finished else { return }
                finished = true
                if let failure {
                    resultLock.withLock { failures.append("asset-\(idx): \(failure)") }
                }
                conn.cancel()
                group.leave()
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    // SOCKS5 no-auth handshake + connect to 192.168.0.144:18080
                    conn.send(content: Data([0x05, 0x01, 0x00]), completion: .contentProcessed { err in
                        if let err { finish("greeting send failed: \(err)"); return }
                        conn.receive(minimumIncompleteLength: 2, maximumLength: 2) { data, _, _, err in
                            if let err { finish("greeting recv failed: \(err)"); return }
                            guard data == Data([0x05, 0x00]) else { finish("bad greeting reply"); return }
                            let req = Data([0x05, 0x01, 0x00, 0x01, 192, 168, 0, 144, UInt8(18080 >> 8), UInt8(18080 & 0xFF)])
                            conn.send(content: req, completion: .contentProcessed { err in
                                if let err { finish("connect send failed: \(err)"); return }
                                conn.receive(minimumIncompleteLength: 10, maximumLength: 10) { data, _, _, err in
                                    if let err { finish("connect recv failed: \(err)"); return }
                                    guard data?.prefix(2) == Data([0x05, 0x00]) else { finish("bad socks reply"); return }
                                    let httpReq = Data("GET /asset-\(idx).js HTTP/1.0\r\nHost: 192.168.0.144:18080\r\n\r\n".utf8)
                                    conn.send(content: httpReq, completion: .contentProcessed { err in
                                        if let err { finish("http send failed: \(err)"); return }
                                        func readUntilEOF() {
                                            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { chunk, _, isComplete, err in
                                                if let chunk, !chunk.isEmpty { collected.append(chunk) }
                                                if let err {
                                                    finish("unexpected error before clean EOF (got \(collected.count) bytes): \(err)")
                                                    return
                                                }
                                                if isComplete {
                                                    let expectedBody = BurstHttp10Transport.expectedBody(for: idx)
                                                    guard let sep = collected.range(of: Data("\r\n\r\n".utf8)) else {
                                                        finish("missing HTTP header separator (got \(collected.count) bytes)")
                                                        return
                                                    }
                                                    let actualBody = collected.subdata(in: sep.upperBound..<collected.count)
                                                    if actualBody != expectedBody {
                                                        finish("body mismatch: got \(actualBody.count) bytes, expected \(expectedBody.count)")
                                                    } else {
                                                        finish(nil)
                                                    }
                                                    return
                                                }
                                                readUntilEOF()
                                            }
                                        }
                                        readUntilEOF()
                                    })
                                }
                            })
                        }
                    })
                case .failed(let err):
                    finish("connection failed: \(err)")
                default:
                    break
                }
            }
            conn.start(queue: clientQ)
        }

        XCTAssertEqual(group.wait(timeout: .now() + 15), .success, "Concurrent HTTP/1.0 downloads timed out")
        XCTAssertTrue(failures.isEmpty, "Failures:\n\(failures.joined(separator: "\n"))")
    }

    /// Simulates a real Strata-like page served over HTTP/1.0 + Connection: close (HTML + 3 CSS +
    /// 15 JS files) through a real WKWebView + MacLocalProxyServer, verifying 100% load completion
    /// with all 15 scripts executed and zero 30% hang.
    @MainActor
    func testWKWebViewLoads18SubresourceHttp10ConnectionClosePageTo100Percent() async throws {
        guard #available(macOS 14.0, *) else { return }

        let upstreamQueue = DispatchQueue(label: "test.strata-http10-upstream")
        let upstreamListener = try NWListener(using: .tcp, on: .any)
        let upstreamReady = DispatchSemaphore(value: 0)
        upstreamListener.stateUpdateHandler = { state in
            if case .ready = state { upstreamReady.signal() }
        }
        upstreamListener.newConnectionHandler = { conn in
            conn.start(queue: upstreamQueue)
            var reqBuf = Data()
            func readReq() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, _ in
                    if let data { reqBuf.append(data) }
                    if reqBuf.range(of: Data("\r\n\r\n".utf8)) == nil && !isComplete {
                        readReq()
                        return
                    }
                    let text = String(data: reqBuf, encoding: .isoLatin1) ?? ""
                    let firstLine = text.components(separatedBy: "\r\n").first ?? ""
                    let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

                    let contentType: String
                    let body: String
                    if path == "/" {
                        contentType = "text/html; charset=utf-8"
                        let cssLinks = (1...3).map { "<link rel='stylesheet' href='/web/style-\($0).css'>" }.joined(separator: "\n")
                        let jsTags = (1...15).map { "<script src='/web/mod-\($0).js'></script>" }.joined(separator: "\n")
                        body = """
                        <!doctype html>
                        <html>
                        <head>
                        <meta charset="utf-8">
                        <title>Strata Test</title>
                        \(cssLinks)
                        <script>window.__mods = [];</script>
                        </head>
                        <body>
                        <div id="app">ready</div>
                        \(jsTags)
                        </body>
                        </html>
                        """
                    } else if path.hasPrefix("/web/style-") {
                        contentType = "text/css; charset=utf-8"
                        let padding = String(repeating: "/* css-pad */", count: 1200)
                        body = "body { color: rgb(12, 34, 56); } \(padding)\n"
                    } else if path.hasPrefix("/web/mod-"), let dot = path.firstIndex(of: ".") {
                        contentType = "application/javascript; charset=utf-8"
                        let num = String(path[path.index(path.startIndex, offsetBy: 9)..<dot])
                        let padding = String(repeating: "// js-pad-0123456789\n", count: 1200)
                        body = "\(padding)window.__mods.push(\(num));\n"
                    } else {
                        contentType = "text/plain"
                        body = "not found"
                    }

                    let bodyData = Data(body.utf8)
                    let header = "HTTP/1.0 200 OK\r\nServer: BaseHTTP/0.6 Python/3.12\r\nConnection: close\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\n\r\n"
                    var response = Data(header.utf8)
                    response.append(bodyData)
                    // Send full HTTP/1.0 response with immediate FIN (matching Python ThreadingHTTPServer).
                    conn.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
            readReq()
        }
        upstreamListener.start(queue: upstreamQueue)
        XCTAssertEqual(upstreamReady.wait(timeout: .now() + 5), .success)
        let upstreamPort = Int(upstreamListener.port!.rawValue)
        defer { upstreamListener.cancel() }

        final class DirectTunnelTransport: MacProxyTunnelTransport, @unchecked Sendable {
            weak var server: MacLocalProxyServer?
            let targetPort: Int
            private let lock = NSLock()
            private var conns: [String: NWConnection] = [:]
            private let q = DispatchQueue(label: "test.strata-transport")

            init(targetPort: Int) { self.targetPort = targetPort }

            func sendTunnelOpen(id: String, host: String, port: Int) -> Bool {
                let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(targetPort))!, using: .tcp)
                lock.withLock { conns[id] = conn }
                conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.server?.onTunnelOpened(id: id)
                        self.pump(id: id, conn: conn)
                    case .failed(let err):
                        self.server?.onTunnelClosed(id: id, reason: err.localizedDescription)
                    default:
                        break
                    }
                }
                conn.start(queue: q)
                return true
            }

            private func pump(id: String, conn: NWConnection) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 48 * 1024) { [weak self] data, _, isComplete, error in
                    guard let self else { return }
                    if let data, !data.isEmpty {
                        self.server?.onTunnelData(id: id, base64Data: data.base64EncodedString())
                    }
                    if isComplete || error != nil {
                        self.server?.onTunnelClosed(id: id, reason: nil)
                        self.lock.withLock { _ = self.conns.removeValue(forKey: id) }
                        return
                    }
                    self.pump(id: id, conn: conn)
                }
            }

            func sendTunnelData(id: String, base64Data: String) -> Bool {
                guard let data = Data(base64Encoded: base64Data),
                      let conn = lock.withLock({ conns[id] }) else { return false }
                conn.send(content: data, completion: .contentProcessed { _ in })
                return true
            }

            func sendTunnelAck(id: String, bytes: Int) -> Bool { true }
            func sendTunnelClose(id: String, reason: String?) -> Bool {
                lock.withLock { conns.removeValue(forKey: id) }?.cancel()
                return true
            }
        }

        let transport = DirectTunnelTransport(targetPort: upstreamPort)
        let proxy = try MacLocalProxyServer(transport: transport, requireSocksAuth: true)
        transport.server = proxy
        defer { proxy.close() }

        let config = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        var proxyCfg = ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: proxy.port)!))
        proxyCfg.applyCredential(username: proxy.authUsername, password: proxy.authPassword)
        proxyCfg.allowFailover = false
        proxyCfg.excludedDomains = []
        store.proxyConfigurations = [proxyCfg]
        config.websiteDataStore = store

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: config)
        final class FinishWaiter: NSObject, WKNavigationDelegate {
            var cont: CheckedContinuation<Void, Error>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                cont?.resume(); cont = nil
            }
            func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
                cont?.resume(throwing: error); cont = nil
            }
            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
                cont?.resume(throwing: error); cont = nil
            }
        }
        let waiter = FinishWaiter()
        webView.navigationDelegate = waiter

        let fakeURL = URL(string: "http://127.0.0.1:58080/")!
        let proxyableURL = MacRemoteBrowserPolicy.toWebViewProxyableURL(fakeURL)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            waiter.cont = cont
            webView.load(URLRequest(url: proxyableURL))
        }

        XCTAssertEqual(webView.estimatedProgress, 1.0, accuracy: 0.01)
        let loadedCount = try await webView.evaluateJavaScript("window.__mods.length") as? Int
        XCTAssertEqual(loadedCount, 15, "All 15 HTTP/1.0 JS modules must finish loading")
        let computedColor = try await webView.evaluateJavaScript("getComputedStyle(document.body).color") as? String
        XCTAssertEqual(computedColor, "rgb(12, 34, 56)", "CSS over HTTP/1.0 must load and apply")
    }

    @MainActor
    func testMacRemoteBrowserSessionClearsStaleErrorStatusOnNextNavigation() {
        let profile = ConnectionSettings(
            relayURL: "ws://127.0.0.1:1",
            hostID: "test-host",
            secret: "",
            tlsFingerprint: "",
            hostName: "Test Mac"
        )
        let session = MacRemoteBrowserSession(profile: profile, initialURL: nil)
        defer { session.close() }

        session.navigate(to: "not a valid url")
        XCTAssertTrue(session.isError)
        XCTAssertTrue(session.status.contains("请输入有效的"))

        session.navigate(to: "http://192.168.0.144:18080/")
        XCTAssertFalse(session.isError)
        XCTAssertFalse(session.status.contains("请输入有效的"), "Stale invalid-URL error must clear when starting a valid navigation")
    }

    /// Opt-in live end-to-end verification through real Relay -> live Host -> MacLocalProxyServer -> WKWebView.
    /// Set TB_LIVE_PROXY_URL (e.g. http://192.168.0.144:18080/) to run.
    @MainActor
    func testLiveProxiedBrowserLoadsTargetURLTo100Percent() async throws {
        guard let rawURL = ProcessInfo.processInfo.environment["TB_LIVE_PROXY_URL"],
              !rawURL.isEmpty else {
            throw XCTSkip("Set TB_LIVE_PROXY_URL to run live proxied browser end-to-end verification")
        }
        let settingsURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".termbridge/settings.json")
        var settings = try MacConnectionStore.loadCLIProfile(from: settingsURL, environment: [:])
        if let hostID = ProcessInfo.processInfo.environment["TB_LIVE_HOST_ID"], !hostID.isEmpty {
            settings.hostID = hostID
        }

        let session = MacRemoteBrowserSession(profile: settings, initialURL: nil)
        defer { session.close() }
        session.web.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)

        for _ in 0..<150 {
            if session.connected || session.isError { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(session.connected, "Proxy session failed to connect: \(session.status)")

        // Trigger invalid-URL error first, then verify navigating to the real target clears it.
        session.navigate(to: "not a valid url")
        XCTAssertTrue(session.isError)

        let start = Date()
        session.navigate(to: rawURL)
        XCTAssertFalse(session.isError)
        XCTAssertFalse(session.status.contains("请输入有效的"))

        // Wait for navigation to begin and finish at 100%.
        var sawLoading = false
        for _ in 0..<250 {
            if session.isLoading { sawLoading = true }
            if (sawLoading || session.progress >= 0.99) && !session.isLoading && session.progress >= 0.99 {
                break
            }
            if session.isError { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)

        XCTAssertFalse(session.isError, "Live proxied load failed: \(session.status)")
        XCTAssertEqual(session.progress, 1.0, accuracy: 0.01, "Page did not finish loading (stuck at \(session.progress))")
        XCTAssertFalse(session.isLoading, "WKWebView remained in loading state")

        let report = try await session.web.evaluateJavaScript("""
        (() => {
          const scripts = Array.from(document.querySelectorAll('script[src]')).map(s => s.getAttribute('src'));
          const styles = Array.from(document.querySelectorAll('link[rel="stylesheet"]')).map(l => l.getAttribute('href'));
          const entries = performance.getEntriesByType('resource').map(e => ({
            name: e.name,
            size: e.decodedBodySize || e.transferSize || 0,
            status: e.responseStatus || 0
          }));
          const loadedMap = new Map(entries.map(e => [e.name, e]));
          const missing = [...scripts, ...styles].filter(rel => {
            const abs = new URL(rel, location.href).href;
            const hit = loadedMap.get(abs);
            return !hit || hit.size === 0;
          });
          return JSON.stringify({
            title: document.title,
            readyState: document.readyState,
            scriptCount: scripts.length,
            styleCount: styles.length,
            resourceCount: entries.length,
            missing,
            bodyTextLen: (document.body?.innerText || '').trim().length
          });
        })()
        """) as? String
        let json = try XCTUnwrap(report)
        print("LIVE_STRATA_REPORT elapsedMs=\(elapsedMs) \(json)")
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["readyState"] as? String, "complete")
        let missing = parsed["missing"] as? [String] ?? ["<parse-error>"]
        XCTAssertTrue(missing.isEmpty, "Missing or 0-byte subresources: \(missing)")
        XCTAssertGreaterThan(parsed["scriptCount"] as? Int ?? 0, 0)
        XCTAssertGreaterThan(parsed["styleCount"] as? Int ?? 0, 0)
    }
}
