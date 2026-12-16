import Darwin
import Foundation

/// Resolve only the requested pane in the selected Herdr server. The server owns its lifecycle.
enum HerdrTerminalIdentity {
    static func launch(paneId: String) throws -> TerminalLaunch {
        let (data, executable) = try snapshot()
        return try launch(paneId: paneId, snapshot: data, executable: executable)
    }

    static func currentAgents() throws -> [AgentRecord] {
        try agents(snapshot: snapshot().0)
    }

    static func rawSnapshotData() throws -> Data {
        try snapshot().0
    }

    /// Reads bounded recent scrollback text directly over Herdr's Unix socket so
    /// Cmd+Shift+P can search beyond the current 40-line visible viewport in ~10ms.
    static func recentPaneContents(
        paneIds: [String],
        lines: Int = 300,
        maxChars: Int = 12_000
    ) -> [String: String] {
        guard !paneIds.isEmpty else { return [:] }
        let env = TerminalLaunch.herdrEnvironment()
        let explicitSocket = env["HERDR_SOCKET_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let socketPath: String
        if let explicitSocket, !explicitSocket.isEmpty {
            socketPath = explicitSocket
        } else if let session = env["HERDR_SESSION"]?.trimmingCharacters(in: .whitespacesAndNewlines), !session.isEmpty {
            return [:]
        } else {
            socketPath = "\(home)/.config/herdr/herdr.sock"
        }
        guard FileManager.default.fileExists(atPath: socketPath) else { return [:] }

        var results: [String: String] = [:]
        results.reserveCapacity(paneIds.count)
        let boundedLines = max(40, min(600, lines))
        let boundedChars = max(1_000, min(32_000, maxChars))

        for (index, paneId) in paneIds.prefix(64).enumerated() where !paneId.isEmpty {
            guard let text = readPaneTextViaSocket(
                socketPath: socketPath,
                requestID: "tb-qs-\(index)",
                paneId: paneId,
                lines: boundedLines
            ) else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let bounded = trimmed.count > boundedChars ? String(trimmed.suffix(boundedChars)) : trimmed
            results["herdr:" + paneId] = bounded
        }
        return results
    }

    private static func readPaneTextViaSocket(
        socketPath: String,
        requestID: String,
        paneId: String,
        lines: Int
    ) -> String? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 1, tv_usec: 200_000)
        _ = withUnsafePointer(to: &tv) { ptr in
            Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
            Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < maxPathLen else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in utf8.enumerated() { raw[i] = byte }
        }
        let addrLen = socklen_t(MemoryLayout.size(ofValue: addr))
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, addrLen)
            }
        }
        guard connected == 0 else { return nil }

        let payload: [String: Any] = [
            "id": requestID,
            "method": "pane.read",
            "params": [
                "pane_id": paneId,
                "source": "recent",
                "format": "text",
                "strip_ansi": true,
                "lines": lines,
            ],
        ]
        guard var encoded = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        encoded.append(0x0A)

        let written = encoded.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
        guard written else { return nil }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        let maxResponseBytes = 512 * 1024
        while responseData.count < maxResponseBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            responseData.append(chunk, count: n)
            if chunk[0..<n].contains(0x0A) { break }
        }
        guard let newline = responseData.firstIndex(of: 0x0A) else { return nil }
        let lineData = responseData.prefix(upTo: newline)
        guard let root = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let read = result["read"] as? [String: Any],
              let text = read["text"] as? String else {
            return nil
        }
        return text
    }

    /// Listing and attaching resolve the same executable and explicit server
    /// environment. A Host context file may describe a different or old server.
    private static func snapshot() throws -> (Data, String) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/herdr", "/opt/homebrew/bin/herdr", "/usr/local/bin/herdr"]
        guard let executable = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw ResolutionError.unavailable
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["api", "snapshot"]
        process.environment = TerminalLaunch.herdrEnvironment()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ResolutionError.unavailable }
        return (data, executable)
    }

    static func agents(snapshot data: Data, now: Date = Date()) throws -> [AgentRecord] {
        let snapshot = try snapshotObject(data)
        guard let panes = snapshot["panes"] as? [[String: Any]] else { throw ResolutionError.invalidSnapshot }
        let workspaces = snapshot["workspaces"] as? [[String: Any]] ?? []
        let agents = snapshot["agents"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        return try panes.map { pane in
            guard let id = pane["pane_id"] as? String, !id.isEmpty else { throw ResolutionError.invalidSnapshot }
            guard seen.insert(id).inserted else { throw ResolutionError.ambiguousPane }
            let workspaceID = pane["workspace_id"] as? String
            let workspace = workspaces.first { $0["workspace_id"] as? String == workspaceID }
            let agent = agents.first { $0["pane_id"] as? String == id }
            let workspaceLabel = nonempty(workspace?["label"] as? String) ?? nonempty(workspaceID)
            let kind = nonempty(pane["display_agent"] as? String)
                ?? nonempty(pane["agent"] as? String)
                ?? nonempty(agent?["agent"] as? String)
            let explicitName = nonempty(agent?["name"] as? String)
                ?? nonempty(pane["title"] as? String)
                ?? nonempty(pane["label"] as? String)
            let resolvedName: String? = {
                if let explicitName {
                    if let kind, explicitName.caseInsensitiveCompare(kind) == .orderedSame, let workspaceLabel {
                        return workspaceLabel
                    }
                    return explicitName
                }
                return workspaceLabel ?? kind
            }()
            let cwd = nonempty(pane["foreground_cwd"] as? String)
                ?? nonempty(agent?["foreground_cwd"] as? String)
                ?? nonempty(pane["cwd"] as? String)
                ?? nonempty(agent?["cwd"] as? String)
            let rawTitle = pane["terminal_title_stripped"] as? String ?? pane["terminal_title"] as? String
            let meaningfulTitle = GlobalAgentContextBuilder.cleanMeaningfulTitle(rawTitle)
            return AgentRecord(sessionId: "herdr:" + id, source: "herdr",
                name: resolvedName,
                workspace: workspaceLabel, paneId: id, agent: kind,
                status: nonempty(agent?["agent_status"] as? String) ?? nonempty(pane["agent_status"] as? String) ?? "unknown",
                preview: meaningfulTitle, lastSeenAt: now.timeIntervalSince1970 * 1000, statusChangedAt: 0, present: true,
                cwd: cwd)
        }
    }

    static func launch(paneId: String, snapshot data: Data, executable: String) throws -> TerminalLaunch {
        let pane = try exactPane(paneId, snapshot: data)
        if let terminalId = pane["terminal_id"] as? String, !terminalId.isEmpty {
            return try TerminalLaunch(herdrExecutable: executable, terminalId: terminalId)
        }
        // Older snapshots can expose a live Agent without terminal_id. Delegate resolution
        // to Herdr's public agent-attach command, retaining the exact pane as the target.
        if let agent = pane["agent"] as? String, !agent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try TerminalLaunch(herdrExecutable: executable, agentPaneId: paneId)
        }
        throw ResolutionError.nativeTerminalUnavailable
    }

    static func terminalId(paneId: String, snapshot data: Data) throws -> String {
        let pane = try exactPane(paneId, snapshot: data)
        guard let terminalId = pane["terminal_id"] as? String, !terminalId.isEmpty else {
            throw ResolutionError.nativeTerminalUnavailable
        }
        return terminalId
    }

    static func paneId(sessionId: String, recordedPaneId: String?) throws -> String {
        guard sessionId.hasPrefix("herdr:") else { throw TerminalLaunch.LaunchError.invalidIdentity }
        let id = String(sessionId.dropFirst("herdr:".count))
        guard !id.isEmpty, recordedPaneId == nil || recordedPaneId == id else {
            throw TerminalLaunch.LaunchError.invalidIdentity
        }
        return id
    }

    private static func exactPane(_ paneId: String, snapshot data: Data) throws -> [String: Any] {
        let snapshot = try snapshotObject(data)
        guard let panes = snapshot["panes"] as? [[String: Any]] else { throw ResolutionError.invalidSnapshot }
        let matches = panes.filter { $0["pane_id"] as? String == paneId }
        guard matches.count == 1 else {
            throw matches.isEmpty ? ResolutionError.missingPane : ResolutionError.ambiguousPane
        }
        return matches[0]
    }

    private static func snapshotObject(_ data: Data) throws -> [String: Any] {
        guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = response["result"] as? [String: Any],
              let snapshot = result["snapshot"] as? [String: Any] else {
            throw ResolutionError.invalidSnapshot
        }
        return snapshot
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    enum ResolutionError: LocalizedError, Equatable {
        case unavailable, missingPane, ambiguousPane, invalidSnapshot, nativeTerminalUnavailable
        var errorDescription: String? {
            switch self {
            case .unavailable:
                return "无法连接本机 Herdr。请确认 Herdr 已安装且服务正在运行。"
            case .missingPane:
                return "当前 Herdr 服务中没有这个会话。请刷新列表；如果使用了其他 Herdr session，请确认 App 和 Host 连接的是同一服务。"
            case .ambiguousPane:
                return "Herdr 返回了重复的 Pane ID，无法安全确定目标终端。请检查 Herdr 服务。"
            case .invalidSnapshot:
                return "无法识别 Herdr 的会话数据。请检查 Herdr 版本；这不表示会话已经关闭。"
            case .nativeTerminalUnavailable:
                return "会话仍在，但当前 Herdr 未提供直接接入所需的终端信息。请更新 Herdr，并确认运行中的服务也已更新。"
            }
        }
    }
}
