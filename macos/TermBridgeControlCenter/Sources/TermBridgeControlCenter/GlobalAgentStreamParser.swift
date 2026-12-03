import CFNetwork
import Foundation

/// Permission mode for the local interactive `agy` Global Orchestrator CLI.
enum GlobalAgentPermissionMode: String, CaseIterable, Identifiable, Sendable {
    case yolo = "yolo"
    case auto = "auto"
    case review = "review"

    static let defaultsKey = "globalAgent.permissionMode"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .yolo: return "YOLO 模式（跳过权限确认）"
        case .auto: return "自动模式（安全操作自动）"
        case .review: return "遵循 CLI 默认权限"
        }
    }

    var shortLabel: String {
        switch self {
        case .yolo: return "YOLO"
        case .auto: return "自动"
        case .review: return "默认权限"
        }
    }

    var cliArguments: [String] {
        switch self {
        case .yolo: return ["--dangerously-skip-permissions"]
        case .auto: return ["--mode", "auto"]
        case .review: return []
        }
    }

    var preToolHookDecision: String {
        switch self {
        case .yolo: return "allow"
        case .auto, .review: return ""
        }
    }

    static var current: GlobalAgentPermissionMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = GlobalAgentPermissionMode(rawValue: raw) else {
            return .yolo
        }
        return mode
    }
}

/// Preferred entry surface when triggering the Global Assistant from the menu bar `✨` icon.
enum GlobalAgentLaunchMode: String, CaseIterable, Identifiable, Sendable {
    case popover = "popover"
    case floating = "floating"

    static let defaultsKey = "globalAgent.launchMode"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .floating: return "打开独立悬浮窗（推荐）"
        case .popover: return "菜单栏内联对话"
        }
    }

    static var current: GlobalAgentLaunchMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = GlobalAgentLaunchMode(rawValue: raw) else {
            return .floating
        }
        return mode
    }
}

/// Curated and dynamically discovered Antigravity CLI (`agy`) models.
struct GlobalAgentModelOption: Identifiable, Equatable, Hashable, Sendable {
    let slug: String
    let displayName: String

    var id: String { slug }

    /// Compact label for the floating input bar (echoing Gemini Desktop's single-label picker).
    var shortLabel: String {
        if let short = Self.shortLabels[slug] { return short }
        return displayName
            .replacingOccurrences(of: "Gemini 4 ", with: "")
            .replacingOccurrences(of: "Gemini ", with: "")
            .replacingOccurrences(of: "Claude ", with: "")
    }

    private static let shortLabels: [String: String] = [
        "gemini-4-neon-xhigh": "Neon XHigh",
        "gemini-4-neon-high": "Neon High",
        "gemini-4-neon-medium": "Neon",
        "gemini-4-neon-low": "Neon Low",
        "gemini-4-hydrogen-xhigh": "Hydrogen XHigh",
        "gemini-4-hydrogen-high": "Hydrogen High",
        "gemini-4-hydrogen-medium": "Hydrogen",
        "gemini-4-hydrogen-low": "Hydrogen Low",
        "gemini-4-carbon-high": "Carbon High",
        "gemini-4-carbon-medium": "Carbon",
        "gemini-4-argon-high": "Argon High",
        "gemini-4-argon-medium": "Argon",
        "gemini-pro-orchestrator-neon": "Orchestrator",
        "gemini-pro-orchestrator": "Orchestrator Carbon",
        "gemini-3.8-flash-high": "Flash High",
        "gemini-3.8-flash-medium": "Flash",
        "gemini-3.8-flash-low": "Flash Low",
        "claude-opus-5-5-high": "Opus 5.5",
        "claude-opus-5-5-medium": "Opus 5.5 Med",
        "claude-sonnet-5-5-high": "Sonnet 5.5",
        "claude-sonnet-5-5-medium": "Sonnet 5.5 Med",
    ]

    static let defaultModelSlug = "gemini-4-neon-medium"

    static let curatedFallback: [GlobalAgentModelOption] = [
        GlobalAgentModelOption(slug: "gemini-4-neon-high", displayName: "Gemini 4 Neon (High)"),
        GlobalAgentModelOption(slug: "gemini-4-neon-medium", displayName: "Gemini 4 Neon (Medium)"),
        GlobalAgentModelOption(slug: "gemini-4-neon-xhigh", displayName: "Gemini 4 Neon (XHigh)"),
        GlobalAgentModelOption(slug: "gemini-4-hydrogen-medium", displayName: "Gemini 4 Hydrogen (Medium)"),
        GlobalAgentModelOption(slug: "gemini-4-hydrogen-high", displayName: "Gemini 4 Hydrogen (High)"),
        GlobalAgentModelOption(slug: "gemini-pro-orchestrator-neon", displayName: "Orchestrator (Neon)"),
        GlobalAgentModelOption(slug: "gemini-3.8-flash-medium", displayName: "Gemini 3.8 Flash (Medium)"),
        GlobalAgentModelOption(slug: "claude-opus-5-5-high", displayName: "Claude Opus 5.5 (High)"),
        GlobalAgentModelOption(slug: "claude-sonnet-5-5-medium", displayName: "Claude Sonnet 5.5 (Medium)"),
    ]

    static func parseModelsOutput(_ raw: String) -> [GlobalAgentModelOption] {
        var results: [GlobalAgentModelOption] = []
        var seen = Set<String>()
        for rawLine in raw.components(separatedBy: .newlines) {
            let cleaned = rawLine.components(separatedBy: "\r").last ?? rawLine
            let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("Fetching"),
                  !trimmed.hasPrefix("Available") else { continue }
            guard let splitIdx = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let slug = String(trimmed[..<splitIdx]).trimmingCharacters(in: .whitespaces)
            let name = String(trimmed[splitIdx...]).trimmingCharacters(in: .whitespaces)
            guard !slug.isEmpty, !name.isEmpty, isValidSlug(slug), seen.insert(slug).inserted else { continue }
            results.append(GlobalAgentModelOption(slug: slug, displayName: name))
        }
        return results
    }

    private static func isValidSlug(_ value: String) -> Bool {
        value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }
}

/// Official Antigravity CLI Hook events emitted by `.agents/hooks.json` in the isolated orchestrator workspace.
enum GlobalAgentHookEvent: Equatable, Sendable {
    case sessionStart(conversationID: String, transcriptPath: String?, modelName: String?)
    case preInvocation(conversationID: String?, transcriptPath: String?, invocationNum: Int, initialNumSteps: Int? = nil)
    case postInvocation(conversationID: String?, transcriptPath: String?, invocationNum: Int)
    case preToolUse(stepIdx: Int, name: String, summary: String?, conversationID: String?, transcriptPath: String?)
    case postToolUse(stepIdx: Int, name: String, error: String?, conversationID: String?, transcriptPath: String?)
    case stop(conversationID: String?, transcriptPath: String?, terminationReason: String?, error: String?, fullyIdle: Bool, continuationActive: Bool = false)
    case ignored
}

enum GlobalAgentHookParser {
    /// Reads ONLY complete `\n`-terminated hook lines starting at `byteOffset`, preventing
    /// partial multi-KB writes from ever being parsed as `.ignored` and skipped forever.
    static func readCompleteLines(
        from fileURL: URL,
        startingAt byteOffset: UInt64
    ) -> (events: [GlobalAgentHookEvent], nextByteOffset: UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return ([], byteOffset)
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > byteOffset else {
            return ([], min(byteOffset, fileSize))
        }
        do {
            try handle.seek(toOffset: byteOffset)
        } catch {
            return ([], byteOffset)
        }
        let chunk = (try? handle.readToEnd()) ?? Data()
        guard let lastNewlineIndex = chunk.lastIndex(of: 0x0A) else {
            // Incomplete line still being flushed by tb-hook.sh; wait for next poll.
            return ([], byteOffset)
        }
        let completeSlice = chunk[..<chunk.index(after: lastNewlineIndex)]
        let nextOffset = byteOffset + UInt64(completeSlice.count)
        let text = String(decoding: completeSlice, as: UTF8.self)
        let events = text
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
            .map(parseLine)
        return (events, nextOffset)
    }

    /// Returns true when a `Stop` hook indicates the foreground turn has ended (even if an
    /// unrelated background task keeps `fullyIdle == false` while `continuationActive == false`).
    static func isForegroundTerminalStop(
        fullyIdle: Bool,
        continuationActive: Bool,
        terminationReason: String?
    ) -> Bool {
        if fullyIdle { return true }
        guard !continuationActive else { return false }
        guard let reason = terminationReason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !reason.isEmpty else {
            return false
        }
        let terminalReasons: Set<String> = [
            "no_tool_call", "model_stop", "end_turn", "stop", "completed",
            "error", "cancelled", "canceled", "user_cancelled", "user_canceled",
            "max_turns", "max_tokens",
        ]
        return terminalReasons.contains(reason)
    }

    static func parseLine(_ line: String) -> GlobalAgentHookEvent {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hook = envelope["hook"] as? String else {
            return .ignored
        }
        let payload = (envelope["payload"] as? [String: Any]) ?? [:]
        let cid = nonEmpty(payload["conversationId"] as? String)
        let transcriptPath = expandTilde(nonEmpty(payload["transcriptPath"] as? String))
        let modelName = nonEmpty(payload["modelName"] as? String)

        switch hook {
        case "SessionStart":
            guard let cid else { return .ignored }
            return .sessionStart(conversationID: cid, transcriptPath: transcriptPath, modelName: modelName)

        case "PreInvocation":
            return .preInvocation(
                conversationID: cid,
                transcriptPath: transcriptPath,
                invocationNum: (payload["invocationNum"] as? Int) ?? 0,
                initialNumSteps: payload["initialNumSteps"] as? Int
            )

        case "PostInvocation":
            return .postInvocation(
                conversationID: cid,
                transcriptPath: transcriptPath,
                invocationNum: (payload["invocationNum"] as? Int) ?? 0
            )

        case "PreToolUse":
            let toolCall = payload["toolCall"] as? [String: Any]
            let name = nonEmpty(toolCall?["name"] as? String) ?? "tool"
            let args = toolCall?["args"] as? [String: Any]
            let stepIdx = (payload["stepIdx"] as? Int) ?? 0
            return .preToolUse(
                stepIdx: stepIdx,
                name: name,
                summary: summarizeToolArgs(args),
                conversationID: cid,
                transcriptPath: transcriptPath
            )

        case "PostToolUse":
            let toolCall = payload["toolCall"] as? [String: Any]
            let name = nonEmpty(toolCall?["name"] as? String) ?? "tool"
            let stepIdx = (payload["stepIdx"] as? Int) ?? 0
            let error = nonEmpty(payload["error"] as? String)
            return .postToolUse(
                stepIdx: stepIdx,
                name: name,
                error: error,
                conversationID: cid,
                transcriptPath: transcriptPath
            )

        case "Stop":
            return .stop(
                conversationID: cid,
                transcriptPath: transcriptPath,
                terminationReason: nonEmpty(payload["terminationReason"] as? String),
                error: nonEmpty(payload["error"] as? String),
                fullyIdle: (payload["fullyIdle"] as? Bool) ?? true,
                continuationActive: (payload["continuationActive"] as? Bool) ?? false
            )

        default:
            return .ignored
        }
    }

    static func summarizeToolArgs(_ args: [String: Any]?) -> String? {
        guard let args else { return nil }
        let keys = ["toolSummary", "CommandLine", "command", "Path", "AbsolutePath", "TargetFile", "Query", "Pattern", "Url"]
        for key in keys {
            if let value = args[key] as? String {
                let clean = compactInline(value, limit: 88)
                if !clean.isEmpty { return clean }
            }
        }
        return nil
    }

    private static func expandTilde(_ path: String?) -> String? {
        guard let path else { return nil }
        if path.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser.path + String(path.dropFirst(1))
        }
        return path
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func compactInline(_ text: String, limit: Int) -> String {
        let squashed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if squashed.count <= limit { return squashed }
        return String(squashed.prefix(limit - 1)) + "…"
    }
}

/// Structured tool call decoded from a `PLANNER_RESPONSE` entry in `transcript.jsonl`.
struct GlobalAgentTranscriptToolCall: Equatable, Sendable {
    let name: String
    let summary: String?
}

/// Decoded entry from Antigravity CLI's authoritative `transcript.jsonl` log.
struct GlobalAgentTranscriptEntry: Equatable, Sendable {
    let stepIndex: Int
    let type: String
    let status: String
    let content: String
    let model: String?
    let toolCalls: [GlobalAgentTranscriptToolCall]

    var toolNames: [String] { toolCalls.map(\.name) }
}

enum GlobalAgentTranscriptDecoder {
    static func parseLines(_ raw: String) -> [GlobalAgentTranscriptEntry] {
        var entries: [GlobalAgentTranscriptEntry] = []
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else {
                continue
            }
            let stepIndex = (obj["step_index"] as? Int) ?? entries.count
            let status = (obj["status"] as? String) ?? ""
            let content = (obj["content"] as? String) ?? ""
            let model = obj["model"] as? String
            let rawCalls = (obj["tool_calls"] as? [[String: Any]]) ?? []
            let toolCalls: [GlobalAgentTranscriptToolCall] = rawCalls.compactMap { call in
                guard let name = call["name"] as? String, !name.isEmpty else { return nil }
                let args = call["args"] as? [String: Any]
                let summary = summarizeTranscriptToolArgs(name: name, args: args)
                return GlobalAgentTranscriptToolCall(name: name, summary: summary)
            }
            entries.append(
                GlobalAgentTranscriptEntry(
                    stepIndex: stepIndex,
                    type: type,
                    status: status,
                    content: content,
                    model: model,
                    toolCalls: toolCalls
                )
            )
        }
        return entries
    }

    static func assistantReplyText(from entries: [GlobalAgentTranscriptEntry], afterStepIndex minStepIndex: Int) -> String {
        let texts = entries
            .filter { $0.stepIndex > minStepIndex && $0.type == "PLANNER_RESPONSE" }
            .map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return texts.joined(separator: "\n\n")
    }

    /// Extracts both streamed assistant text and structured tool calls with cleaned stdout/output previews.
    static func extractTurnTimeline(
        from entries: [GlobalAgentTranscriptEntry],
        afterStepIndex minStepIndex: Int
    ) -> (replyText: String, toolSteps: [GlobalAgentToolStep]) {
        var replyParts: [String] = []
        var toolSteps: [GlobalAgentToolStep] = []
        var pendingResultIndices: [Int] = []

        for entry in entries where entry.stepIndex > minStepIndex {
            switch entry.type {
            case "PLANNER_RESPONSE":
                let text = entry.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    replyParts.append(text)
                }
                if !entry.toolCalls.isEmpty {
                    pendingResultIndices.removeAll()
                    for (offset, call) in entry.toolCalls.enumerated() {
                        let stepID = "tr-\(entry.stepIndex)-\(offset)-\(call.name)"
                        let step = GlobalAgentToolStep(
                            id: stepID,
                            stepIndex: entry.stepIndex + offset + 1,
                            name: call.name,
                            state: "ACTIVE",
                            summary: call.summary
                        )
                        pendingResultIndices.append(toolSteps.count)
                        toolSteps.append(step)
                    }
                }
            case "GENERIC":
                let preview = cleanToolOutputPreview(entry.content)
                let failed = isToolOutputFailure(entry.content)
                if !pendingResultIndices.isEmpty {
                    let targetIdx = pendingResultIndices.removeFirst()
                    toolSteps[targetIdx].state = "DONE"
                    toolSteps[targetIdx].outputPreview = preview
                    if failed {
                        toolSteps[targetIdx].error = preview ?? "命令执行失败"
                    }
                } else if let preview, !preview.isEmpty {
                    let stepID = "tr-res-\(entry.stepIndex)"
                    toolSteps.append(
                        GlobalAgentToolStep(
                            id: stepID,
                            stepIndex: entry.stepIndex,
                            name: "tool",
                            state: "DONE",
                            summary: "工具输出",
                            outputPreview: preview,
                            error: failed ? preview : nil
                        )
                    )
                }
            default:
                break
            }
        }
        return (replyParts.joined(separator: "\n\n"), toolSteps)
    }

    static func cleanToolOutputPreview(_ raw: String, maxLines: Int = 8, maxChars: Int = 560) -> String? {
        guard !raw.isEmpty else { return nil }
        var kept: [String] = []
        var sawCommandOutputHeader = false
        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !kept.isEmpty && kept.last != "" { kept.append("") }
                continue
            }
            if trimmed.hasPrefix("Created At:") || trimmed.hasPrefix("Completed At:") {
                continue
            }
            if trimmed == "Command exited with code 0." {
                continue
            }
            if trimmed == "Command output:" {
                sawCommandOutputHeader = true
                continue
            }
            if trimmed.hasPrefix("The tool's output was truncated due to") {
                continue
            }
            if trimmed.hasPrefix("Showing lines ") && kept.isEmpty {
                kept.append(trimmed)
                continue
            }
            kept.append(rawLine.replacingOccurrences(of: "\r", with: ""))
            if kept.count >= maxLines { break }
        }
        while kept.last == "" { kept.removeLast() }
        guard !kept.isEmpty else {
            return sawCommandOutputHeader ? "（无输出）" : nil
        }
        let joined = kept.joined(separator: "\n")
        if joined.count <= maxChars { return joined }
        return String(joined.prefix(maxChars - 1)) + "…"
    }

    private static func isToolOutputFailure(_ raw: String) -> Bool {
        if raw.contains("[FAIL ") || (raw.contains("Command exited with code ") && !raw.contains("Command exited with code 0")) {
            return true
        }
        return raw.hasPrefix("ERROR:") || raw.contains("\nERROR:")
    }

    private static func summarizeTranscriptToolArgs(name: String, args: [String: Any]?) -> String? {
        guard let args else { return nil }
        if let summary = GlobalAgentHookParser.summarizeToolArgs(args) {
            let unquoted = summary.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !unquoted.isEmpty { return unquoted }
        }
        if name.contains("run_checks"), let cmds = args["commands"] as? String {
            let clean = cmds.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            if !clean.isEmpty {
                return clean.count <= 88 ? clean : String(clean.prefix(87)) + "…"
            }
        }
        return nil
    }

    static func maxStepIndex(in entries: [GlobalAgentTranscriptEntry]) -> Int {
        entries.map(\.stepIndex).max() ?? -1
    }

    /// Returns true when `transcript.jsonl` already contains a terminal assistant `PLANNER_RESPONSE`
    /// (`status == "DONE"` / `"CORTEX_STEP_STATUS_DONE"`, non-empty text, no pending `tool_calls`)
    /// after `minStepIndex`.
    static func isTurnCompletedInTranscript(
        entries: [GlobalAgentTranscriptEntry],
        afterStepIndex minStepIndex: Int
    ) -> Bool {
        let meaningful = entries.filter {
            $0.stepIndex > minStepIndex
                && ($0.type == "USER_INPUT" || $0.type == "PLANNER_RESPONSE" || $0.type == "GENERIC")
        }
        guard let last = meaningful.last else { return false }
        let normalizedStatus = last.status.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let isDone = normalizedStatus == "DONE" || normalizedStatus == "CORTEX_STEP_STATUS_DONE"
        return last.type == "PLANNER_RESPONSE"
            && isDone
            && last.toolCalls.isEmpty
            && !last.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Deterministic defense-in-depth completion decision when the `Stop` hook is delayed, dropped,
/// or omitted by an updated `agy` CLI. Never finalizes while an invocation or spinner is active.
enum GlobalAgentTurnCompletionFallback {
    static func shouldFinalize(
        now: Date,
        hasReplyText: Bool,
        hasRunningTools: Bool,
        invocationInFlight: Bool,
        transcriptCompletedSince: Date?,
        pureTextPostInvocationAt: Date?,
        ptyIdleSince: Date?,
        isPTYIdleAtPrompt: Bool,
        hasPTYBusyIndicator: Bool
    ) -> Bool {
        guard !invocationInFlight, !hasPTYBusyIndicator else { return false }

        // Path 2a: transcript has terminal PLANNER_RESPONSE (DONE, no tools) AND PTY is idle at prompt.
        if let completedSince = transcriptCompletedSince,
           !hasRunningTools,
           isPTYIdleAtPrompt,
           now.timeIntervalSince(completedSince) >= 1.2 {
            return true
        }

        // Path 2b: pure-text PostInvocation (0 tool calls) + terminal transcript, resilient to any TUI chrome changes.
        if let completedSince = transcriptCompletedSince,
           let postInvAt = pureTextPostInvocationAt,
           !hasRunningTools,
           now.timeIntervalSince(completedSince) >= 2.0,
           now.timeIntervalSince(postInvAt) >= 2.0 {
            return true
        }

        // Path 3: pure-PTY stable idle prompt after visible reply text (even if transcript discovery missed).
        // When a stale PreToolUse never received PostToolUse, allow a longer 4.0s frozen-idle threshold
        // because agy always displays a spinner + `esc to cancel` while any foreground tool is active.
        if hasReplyText,
           isPTYIdleAtPrompt,
           let idleSince = ptyIdleSince {
            let requiredIdle: TimeInterval = hasRunningTools ? 4.0 : 2.5
            if now.timeIntervalSince(idleSince) >= requiredIdle {
                return true
            }
        }

        return false
    }
}

/// Extracts real-time streaming status and prose tokens from `agy`'s rendered `SwiftTerm` viewport
/// BEFORE the current model step commits to `transcript.jsonl`.
struct GlobalAgentPTYStreamSnapshot: Equatable, Sendable {
    let liveActivity: String?
    let liveProse: String?
}

enum GlobalAgentPTYStreamExtractor {
    private static let spinnerChars = CharacterSet(charactersIn: "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")

    static func extract(viewportLines: [String]) -> GlobalAgentPTYStreamSnapshot {
        let cleanedViewport = viewportLines.map(sanitizeViewportLine)
        var endIdx = cleanedViewport.count
        while endIdx > 0 {
            let trimmed = cleanedViewport[endIdx - 1].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isFooterChrome(trimmed) {
                endIdx -= 1
            } else {
                break
            }
        }
        guard endIdx > 0 else {
            return GlobalAgentPTYStreamSnapshot(liveActivity: nil, liveProse: nil)
        }
        let body = Array(cleanedViewport[0..<endIdx])

        var promptStartIdx = -1
        for i in stride(from: body.count - 1, through: 0, by: -1) {
            let trimmed = body[i].trimmingCharacters(in: .whitespaces)
            if (trimmed.hasPrefix("> ") || trimmed.hasPrefix("› ")) && trimmed.count > 2 {
                promptStartIdx = i
                break
            }
        }
        guard promptStartIdx >= 0 else {
            return GlobalAgentPTYStreamSnapshot(liveActivity: nil, liveProse: nil)
        }

        var cursor = promptStartIdx + 1
        while cursor < body.count {
            let trimmed = body[cursor].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isRuleLine(trimmed) || isActivityMarkerLine(trimmed) {
                break
            }
            if body[cursor].hasPrefix("  ") {
                break
            }
            cursor += 1
        }

        guard cursor < body.count else {
            return GlobalAgentPTYStreamSnapshot(liveActivity: nil, liveProse: nil)
        }

        let turnLines = Array(body[cursor...])
        var lastActivityLine: String?
        var lastActivityIdx = -1

        for (idx, line) in turnLines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isActivityMarkerLine(trimmed) {
                lastActivityIdx = idx
                lastActivityLine = cleanActivityLabel(trimmed)
            }
        }

        let proseStart = lastActivityIdx + 1
        var proseLines: [String] = []
        if proseStart < turnLines.count {
            let candidateLines = dropThroughLastInjectedClosingTag(Array(turnLines[proseStart...]))
            var inInjectedBlock = false
            for line in candidateLines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if isInjectedContextClosingLine(trimmed) {
                    inInjectedBlock = false
                    continue
                }
                if isInjectedContextOpeningLine(trimmed) {
                    inInjectedBlock = true
                    continue
                }
                if inInjectedBlock {
                    continue
                }
                if isInjectedContextStandaloneLine(trimmed) {
                    continue
                }
                if isRuleLine(trimmed) || isNoiseProseLine(trimmed) { continue }
                if trimmed.isEmpty {
                    if !proseLines.isEmpty && proseLines.last != "" { proseLines.append("") }
                    continue
                }
                let unindented = line.hasPrefix("  ") ? String(line.dropFirst(2)) : line
                proseLines.append(unindented)
            }
        }
        while proseLines.last == "" { proseLines.removeLast() }
        let liveProse = proseLines.isEmpty ? nil : proseLines.joined(separator: "\n")
        return GlobalAgentPTYStreamSnapshot(liveActivity: lastActivityLine, liveProse: liveProse)
    }

    /// Removes any leading lines up through the last TermBridge injected-context closing marker,
    /// handling viewports where the opening marker scrolled off the top of the PTY.
    private static func dropThroughLastInjectedClosingTag(_ lines: [String]) -> [String] {
        var lastCloseIdx = -1
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isInjectedContextClosingLine(trimmed) {
                lastCloseIdx = idx
            }
        }
        guard lastCloseIdx >= 0 else { return lines }
        let next = lastCloseIdx + 1
        return next < lines.count ? Array(lines[next...]) : []
    }

    private static func isInjectedContextOpeningLine(_ trimmed: String) -> Bool {
        trimmed.contains("[TermBridge Context]")
            || trimmed.contains("[TermBridge Live Agent Fleet")
            || trimmed.contains("[TermBridge Other Connected Hosts")
            || trimmed.contains("[TermBridge Recent Cross-Device Events")
            || trimmed.contains("[TermBridge 全局统筹指引]")
            || trimmed.hasPrefix("当前客户端连接模式：")
    }

    private static func isInjectedContextClosingLine(_ trimmed: String) -> Bool {
        trimmed.contains("[/TermBridge Context]")
            || trimmed.contains("[/TermBridge Live Agent Fleet]")
            || trimmed.contains("[/TermBridge Other Connected Hosts]")
            || trimmed.contains("[/TermBridge Recent Cross-Device Events]")
            || trimmed.contains("[/TermBridge 全局统筹指引]")
    }

    private static func isInjectedContextStandaloneLine(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("[Pasted text #")
            || trimmed.contains("Full excerpts: read LIVE_FLEET.json")
            || trimmed.contains("Recent events dossier: read RECENT_EVENTS.json")
            || trimmed.contains("你是 TermBridge macOS 全局统筹助手")
            || trimmed.contains("常用命令（优先直接用，不要盲查）")
            || trimmed.contains("跨设备 / 远端 Mac 查询与执行")
            || trimmed.contains("Agent 舰队与实时事件查询")
            || trimmed.contains("精准干预会话（注意区分本机与远端）")
            || trimmed.contains("回答原则：中文简明直答，明确标出")
    }

    static func mergeStreamingReply(committed: String, liveProse: String?) -> String {
        let base = committed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawLive = liveProse?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLive.isEmpty else {
            return base
        }
        guard !base.isEmpty else { return rawLive }
        let normBase = normalizedCompare(base)
        let normLive = normalizedCompare(rawLive)
        if normBase.contains(normLive) { return base }
        if normLive.contains(normBase) { return rawLive }
        let probe = String(normLive.prefix(min(48, normLive.count)))
        if probe.count >= 16, normBase.contains(probe) {
            return base
        }
        return base + "\n\n" + rawLive
    }

    /// Returns true when the bottom of the PTY viewport shows an active spinner or `esc to cancel/interrupt`.
    static func hasActiveBusyIndicator(viewportLines: [String]) -> Bool {
        let nonEmpty = viewportLines
            .map { sanitizeViewportLine($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return false }

        let activeSpinners = CharacterSet(charactersIn: "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏◐◑◒◓")
        for line in nonEmpty.suffix(10) {
            let lower = line.lowercased()
            if lower.contains("esc to cancel") || lower.contains("esc to interrupt") {
                return true
            }
            if let first = line.unicodeScalars.first, activeSpinners.contains(first) {
                return true
            }
        }
        return false
    }

    /// Returns true when the PTY viewport bottom shows an idle input prompt (`>` / `›` / `❯`) with TUI
    /// footer chrome and NO active spinner or `esc to cancel/interrupt` indicator.
    static func isIdleAtInputPrompt(viewportLines: [String]) -> Bool {
        let nonEmpty = viewportLines
            .map { sanitizeViewportLine($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return false }
        guard !hasActiveBusyIndicator(viewportLines: viewportLines) else { return false }

        // Use suffix(10) so narrow 70-col wrapped footers or update banners never push `>` out of window.
        let bottom = Array(nonEmpty.suffix(10))
        let hasIdleFooter = bottom.contains { line in
            let lower = line.lowercased()
            return lower.hasPrefix("ctx ")
                || lower.contains(" ctx ")
                || lower.hasPrefix("? for ")
                || lower.contains("for shortcuts")
                || lower.contains("gemini-weekly")
                || lower.contains("tok/s")
                || lower.hasPrefix("auto · ")
                || lower.contains("auto · gemini")
                || lower.contains("auto · claude")
                || lower.hasPrefix("yolo · ")
                || lower.hasPrefix("plan · ")
                || lower.hasPrefix("review · ")
                || lower.hasPrefix("auto mode:")
                || lower.contains("shift+tab")
                || lower.contains("bypass permissions")
                || lower.contains("dangerously-skip-permissions")
        }
        guard hasIdleFooter else { return false }

        let hasIdlePrompt = bottom.enumerated().contains { idx, line in
            if line == ">" || line == "›" || line == "❯" {
                return true
            }
            // Accept placeholder ghost text inside the bottom input box (e.g. `> Ask anything...`),
            // bounded by rule lines (`───`) or directly above the idle footer.
            if line.hasPrefix("> ") || line.hasPrefix("› ") || line.hasPrefix("❯ ") {
                let prevIsRule = idx > 0 && isRuleLine(bottom[idx - 1])
                let nextIsRuleOrFooter = idx + 1 < bottom.count && (isRuleLine(bottom[idx + 1]) || isFooterChrome(bottom[idx + 1]))
                if prevIsRule && nextIsRuleOrFooter {
                    return true
                }
            }
            return false
        }
        return hasIdlePrompt
    }

    private static func sanitizeViewportLine(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            if scalar.value == 0 || scalar.value == 0xFFFD {
                out.append(" ")
            } else if scalar.value < 0x20 && scalar != "\t" {
                continue
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func normalizedCompare(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func isFooterChrome(_ trimmed: String) -> Bool {
        if trimmed == ">" || trimmed == "›" || isRuleLine(trimmed) { return true }
        let lower = trimmed.lowercased()
        return lower.hasPrefix("ctx ")
            || lower.contains(" ctx ")
            || lower.hasPrefix("? for ")
            || lower.contains("for shortcuts")
            || lower.contains("gemini-weekly")
            || lower.contains("tok/s")
            || lower.hasPrefix("auto · ")
            || lower.contains("auto · gemini")
            || lower.contains("auto · claude")
            || lower.hasPrefix("yolo · ")
            || lower.hasPrefix("plan · ")
            || lower.hasPrefix("review · ")
            || lower.hasPrefix("auto mode:")
            || lower.contains("shift+tab")
            || lower.hasPrefix("esc to ")
            || lower.contains("esc to cancel")
            || lower.contains("esc to interrupt")
    }

    private static func isRuleLine(_ trimmed: String) -> Bool {
        guard !trimmed.isEmpty else { return false }
        let stripped = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "─━═—-_· "))
        return stripped.isEmpty
    }

    private static func isActivityMarkerLine(_ trimmed: String) -> Bool {
        if trimmed.hasPrefix("○ ") || trimmed.hasPrefix("● ") || trimmed.hasPrefix("⏺ ")
            || trimmed.hasPrefix("◐ ") || trimmed.hasPrefix("◑ ") || trimmed.hasPrefix("◒ ") || trimmed.hasPrefix("◓ ") {
            return true
        }
        if let first = trimmed.unicodeScalars.first, spinnerChars.contains(first) {
            return true
        }
        return false
    }

    private static func isNoiseProseLine(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        return lower.hasPrefix("antigravity cli ")
            || lower.hasPrefix("do you trust ")
            || lower.hasPrefix("yes, i trust")
            || lower.hasPrefix("(ctrl+o")
            || lower.hasSuffix("(ctrl+o to expand)")
            || isFooterChrome(trimmed)
    }

    private static func cleanActivityLabel(_ trimmed: String) -> String {
        var clean = trimmed
        while let first = clean.unicodeScalars.first,
              spinnerChars.contains(first) || CharacterSet(charactersIn: "○●⏺◐◑◒◓ ").contains(first) {
            clean.removeFirst()
        }
        clean = clean.replacingOccurrences(of: "(ctrl+o to expand)", with: "").trimmingCharacters(in: .whitespaces)
        if clean.count <= 72 { return clean }
        return String(clean.prefix(71)) + "…"
    }
}

/// Prepares the isolated TermBridge Global Agent workspace with official `.agents/hooks.json`.
/// Per Antigravity CLI Hooks spec:
/// - `SessionStart`, `PreInvocation`, `PostInvocation`, `Stop` use FLAT handler arrays.
/// - `PreToolUse`, `PostToolUse` use GROUPED `{matcher, hooks}` arrays.
/// Never injects `systemMessage` via hooks; context is passed cleanly inside the User Prompt.
/// Never modifies `~/.gemini/config/hooks.json` or `~/.gemini/antigravity-cli/settings.json`.
enum GlobalAgentWorkspaceHooks {
    static func defaultWorkspaceURL(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> URL {
        URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".termbridge/global-agent-workspace", isDirectory: true)
    }

    static func ensureInstalled(in workspaceURL: URL) throws {
        let fm = FileManager.default
        let agentsDir = workspaceURL.appendingPathComponent(".agents", isDirectory: true)
        try fm.createDirectory(at: agentsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let scriptURL = agentsDir.appendingPathComponent("tb-hook.sh")
        let script = """
        #!/bin/sh
        EVENT_NAME="$1"
        PAYLOAD=$(cat)
        if [ -n "${TB_GLOBAL_HOOK_EVENTS:-}" ]; then
          JQ_BIN=""
          for candidate in /usr/bin/jq /opt/homebrew/bin/jq /usr/local/bin/jq; do
            if [ -x "$candidate" ]; then JQ_BIN="$candidate"; break; fi
          done
          [ -n "$JQ_BIN" ] || JQ_BIN=$(command -v jq 2>/dev/null || true)
          if [ -n "$JQ_BIN" ]; then
            # Strip multi-KB fields (lastUserInput, tool outputs) so every JSONL record stays
            # well under POSIX PIPE_BUF (4 KiB) and appends in a single atomic write().
            COMPACT=$(printf '%s' "$PAYLOAD" | "$JQ_BIN" -sc --arg hook "$EVENT_NAME" '
              {
                hook: $hook,
                payload: (
                  (.[0] // {})
                  | del(.lastUserInput, .workspacePaths, .artifactDirectoryPath)
                  | if (.toolCall | type) == "object" then
                      .toolCall |= (
                        del(.result, .output)
                        | if (.args | type) == "object" then
                            .args |= with_entries(
                              select(.key == "toolSummary" or .key == "CommandLine" or .key == "command" or .key == "Path" or .key == "AbsolutePath" or .key == "TargetFile" or .key == "Query" or .key == "Pattern" or .key == "Url")
                              | .value |= (if type == "string" then .[0:160] else null end)
                            )
                          else . end
                      )
                    else . end
                )
              }
            ' 2>/dev/null) || COMPACT=""
            if [ -n "$COMPACT" ]; then
              printf '%s\\n' "$COMPACT" >> "$TB_GLOBAL_HOOK_EVENTS" 2>/dev/null || true
            else
              "$JQ_BIN" -nc --arg hook "$EVENT_NAME" '{hook: $hook, payload: {}}' >> "$TB_GLOBAL_HOOK_EVENTS" 2>/dev/null || true
            fi
          else
            printf '{"hook":"%s","payload":{}}\\n' "$EVENT_NAME" >> "$TB_GLOBAL_HOOK_EVENTS" 2>/dev/null || true
          fi
        fi

        if [ "$EVENT_NAME" = "PreToolUse" ] && [ -n "${TB_GLOBAL_PRETOOL_DECISION:-}" ]; then
          printf '{"decision":"%s"}\\n' "$TB_GLOBAL_PRETOOL_DECISION"
        elif [ "$EVENT_NAME" = "Stop" ]; then
          printf '{"decision":"allow"}\\n'
        else
          printf '{}\\n'
        fi
        """
        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let cmd = scriptURL.path
        let hooksConfig: [String: Any] = [
            "termbridge-global-orchestrator": [
                "SessionStart": [["type": "command", "command": "\"\(cmd)\" SessionStart", "timeout": 10]],
                "PreInvocation": [["type": "command", "command": "\"\(cmd)\" PreInvocation", "timeout": 10]],
                "PostInvocation": [["type": "command", "command": "\"\(cmd)\" PostInvocation", "timeout": 10]],
                "PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": "\"\(cmd)\" PreToolUse", "timeout": 10]]]],
                "PostToolUse": [["matcher": "*", "hooks": [["type": "command", "command": "\"\(cmd)\" PostToolUse", "timeout": 10]]]],
                "Stop": [["type": "command", "command": "\"\(cmd)\" Stop", "timeout": 10]],
            ]
        ]
        let hooksData = try JSONSerialization.data(withJSONObject: hooksConfig, options: [.prettyPrinted, .sortedKeys])
        try hooksData.write(to: agentsDir.appendingPathComponent("hooks.json"), options: .atomic)
    }

    static func isWorkspaceTrusted(
        _ workspaceURL: URL,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        let settingsURL = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".gemini/antigravity-cli/settings.json")
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let trusted = json["trustedWorkspaces"] as? [String] else {
            return false
        }
        let target = workspaceURL.standardizedFileURL.path
        return trusted.contains { entry in
            let norm = URL(fileURLWithPath: entry).standardizedFileURL.path
            return target == norm || target.hasPrefix(norm + "/")
        }
    }
}

/// Enriched live Agent entry combining Herdr snapshot metadata + TermBridge Host `context.json` excerpts.
struct GlobalAgentFleetEntry: Equatable, Sendable {
    let sessionId: String
    let paneId: String?
    let workspace: String
    let displayName: String
    let agent: String
    let status: String
    let cwd: String?
    let agentSessionId: String?
    let task: String?
    let latest: String?
    let recentPrompts: [String]
    let contextExcerpt: String?

    var cwdShort: String {
        guard let cwd, !cwd.isEmpty else { return "-" }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }
}

/// Two-tier fleet context builder:
/// - Tier 1A: Static Orchestrator & Herdr Intervention Playbook (injected ONCE on SessionStart).
/// - Tier 1B: Deterministic compact 1-line-per-pane digest with real `task` + `latest` (no volatile timestamp, injected only on change).
/// - Tier 2: Full `LIVE_FLEET.json` dossier written to the workspace root for instant deep lookup.
enum GlobalAgentContextBuilder {
    static let orchestratorBrief = """
    [TermBridge 全局统筹指引]
    你是 TermBridge macOS 全局统筹助手，运行在原生交互式 `agy` CLI 中，负责快速回答所有运行中 Agent 与多台 Mac/设备的状态，并按需通过 `tb` / `tb peer` / `herdr` 查询与干预。

    常用命令（优先直接用，不要盲查）：
    1. 跨设备 / 远端 Mac 查询与执行（`tb peer` 与拓扑）：
       - 列出当前 Host 下所有在线 Peer 设备及 `deviceId`：`tb peer list`
       - 查看中转拓扑与所有在线 Host/客户端：`tb topology` 或 `tb peer topology`
       - 查看某台设备开放的目录与权限：`tb peer info --device <deviceId>`
       - 在指定远端 Mac 执行命令：`tb peer exec --device <deviceId> -- <命令>`
       - 读取/列举远端 Mac 文件：`tb peer ls --device <deviceId> <路径>`、`tb peer read --device <deviceId> <路径>`
    2. Agent 舰队与实时事件查询：
       - 上方内联的 `[TermBridge Live Agent Fleet]` 与 `[TermBridge Other Connected Hosts]` 已列出本机与各在线 Host 的实时会话，`[TermBridge Recent Cross-Device Events]` 已列出刚发生的完成/阻塞/超时事件，一般问“有多少个 Agent / 刚刚哪个完成了”可直接作答，无需盲查！
       - 需要更长终端输出或完整事件历史时，先 `read_file` 当前目录的 `LIVE_FLEET.json` 或 `RECENT_EVENTS.json`。
       - 按关键词跨会话搜索：`tb context search <关键词>`；查看 Host 会话列表：`tb ls`。
    3. 精准干预会话（注意区分本机与远端）：
       - 若目标会话在**本机 Herdr**：
         - 读终端：`herdr pane read <pane_id> --lines 80`
         - 继续 `idle`/`done` 会话：`herdr agent prompt <pane_id> "<指令>" --wait --until working --timeout 15000`
         - 需要等对方出结果再转述给用户时：后台运行 `herdr agent wait <pane_id> --until done,waiting,error --timeout 300000 && herdr pane read <pane_id> --lines 140`，完成后系统会自动唤醒你，届时务必读取最新输出并简明转述给用户
         - `blocked`/`waiting` 先 `herdr pane read` 确认提示内容；`unknown`（退回 shell）用 `herdr pane run <pane_id> "<命令>"`
       - 若目标会话在**远端 Host**（非本机）：切勿在本机 `herdr` 里瞎找远端 pane！请先 `tb peer list` 找到目标 Mac 的 `deviceId`，再通过 `tb peer exec --device <deviceId> -- herdr ...` 或 `tb` 命令操作。
    4. 回答原则：中文简明直答，明确标出 `workspace` + `pane_id`（以及所属设备）；未经工具实测不得编造。
    [/TermBridge 全局统筹指引]
    """

    /// Builds the User Prompt actually delivered to `agy` (UI bubble still displays only the user's own text).
    /// - Turn 1 (`includeFullPlaybook == true`): attaches connection scope + live fleet digest + `tb peer`/`herdr` playbook directly in the user prompt.
    /// - Turn 2+ (`fleetDigestChanged == true`): attaches ONLY the compact updated fleet table.
    /// - Turn 2+ unchanged: sends the raw user prompt untouched.
    static func composeUserTurnPrompt(
        userPrompt: String,
        compactFleetDigest: String,
        sourceName: String,
        isRemoteHost: Bool,
        remoteHostID: String?,
        includeFullPlaybook: Bool,
        fleetDigestChanged: Bool,
        otherHostsDigest: String? = nil,
        recentEventsDigest: String? = nil,
        eventsChanged: Bool = false
    ) -> String {
        let cleanPrompt = userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraHosts = otherHostsDigest?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let eventsBlock = recentEventsDigest?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let shouldAttachEvents = !eventsBlock.isEmpty && (includeFullPlaybook || eventsChanged)

        guard includeFullPlaybook || fleetDigestChanged || shouldAttachEvents else {
            return cleanPrompt
        }
        let targetNote: String
        if isRemoteHost {
            let idPart = (remoteHostID?.isEmpty == false) ? " (hostId=\(remoteHostID!))" : ""
            targetNote = "当前客户端连接模式：远端 Host「\(sourceName)」\(idPart)。下方 Agent 列表来自该远端 Host；本机 `herdr` 只能看到本机窗格，查询或干预远端设备/Agent 请优先使用 `tb peer list` / `tb peer exec --device <id> -- ...` / `tb`。"
        } else {
            targetNote = "当前客户端连接模式：本机 Host（\(sourceName)）。可直接使用本机 `herdr`、`tb` 以及 `tb peer list` / `tb peer exec` 管理本机与已连接的远端 Mac。"
        }

        var sections: [String] = []
        if includeFullPlaybook || fleetDigestChanged {
            sections.append(targetNote)
            sections.append(compactFleetDigest)
            if !extraHosts.isEmpty {
                sections.append(extraHosts)
            }
        }
        if shouldAttachEvents {
            sections.append(eventsBlock)
        }
        if includeFullPlaybook {
            sections.append(orchestratorBrief)
        }
        return """
        \(cleanPrompt)

        [TermBridge Context]
        \(sections.joined(separator: "\n\n"))
        [/TermBridge Context]
        """
    }

    /// Builds enriched fleet entries by merging live `AgentRecord`s, live `herdr api snapshot`,
    /// and fresh `~/.termbridge/context.json` records + recent user messages.
    static func enrichFleet(
        agents: [AgentRecord],
        herdrSnapshotData: Data? = nil,
        contextJSONData: Data? = nil
    ) -> [GlobalAgentFleetEntry] {
        var paneMeta: [String: (title: String?, cwd: String?, agentSession: String?)] = [:]
        if let herdrSnapshotData,
           let root = try? JSONSerialization.jsonObject(with: herdrSnapshotData) as? [String: Any],
           let result = root["result"] as? [String: Any],
           let snapshot = result["snapshot"] as? [String: Any],
           let panes = snapshot["panes"] as? [[String: Any]] {
            for pane in panes {
                guard let pid = pane["pane_id"] as? String, !pid.isEmpty else { continue }
                let title = pane["terminal_title_stripped"] as? String ?? pane["terminal_title"] as? String
                let cwd = pane["foreground_cwd"] as? String ?? pane["cwd"] as? String
                let agSession = (pane["agent_session"] as? [String: Any])?["value"] as? String
                paneMeta["herdr:" + pid] = (title, cwd, agSession)
            }
        }

        var ctxRecords: [String: (preview: String?, context: String?, historyLatest: String?)] = [:]
        var userMessagesBySid: [String: [String]] = [:]
        if let contextJSONData,
           let root = try? JSONSerialization.jsonObject(with: contextJSONData) as? [String: Any] {
            if let records = root["records"] as? [[String: Any]] {
                for rec in records {
                    guard let sid = rec["sessionId"] as? String else { continue }
                    let preview = rec["preview"] as? String
                    let context = rec["context"] as? String
                    let history = (rec["history"] as? [[String: Any]])?.last?["summary"] as? String
                    ctxRecords[sid] = (preview, context, history)
                }
            }
            if let messages = root["userMessages"] as? [[String: Any]] {
                for msg in messages {
                    guard let sid = msg["sessionId"] as? String,
                          let text = msg["text"] as? String,
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    userMessagesBySid[sid, default: []].append(text)
                }
            }
        }

        return agents.map { agent in
            let meta = paneMeta[agent.sessionId]
            let ctx = ctxRecords[agent.sessionId]
            let directUserMsgs = userMessagesBySid[agent.sessionId] ?? []
            let extractedPrompts = extractTerminalPrompts(from: ctx?.context ?? "")
            let allPrompts = Array((directUserMsgs + extractedPrompts).suffix(4))

            let meaningfulTitle = cleanMeaningfulTitle(meta?.title)
            let task = meaningfulTitle
                ?? directUserMsgs.first.map { inline($0, limit: 100) }
                ?? extractedPrompts.last.map { inline($0, limit: 100) }
                ?? cleanSubstantiveLine(ctx?.historyLatest)
                ?? cleanSubstantiveLine(agent.preview)

            let latest = extractLatestProgress(
                context: ctx?.context,
                preview: ctx?.preview ?? agent.preview,
                excluding: task
            )

            let excerpt = ctx?.context.map { raw -> String in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.count <= 1200 ? trimmed : String(trimmed.suffix(1200))
            }

            return GlobalAgentFleetEntry(
                sessionId: agent.sessionId,
                paneId: agent.paneId,
                workspace: inline(agent.workspace ?? "-", limit: 40),
                displayName: inline(agent.displayName, limit: 50),
                agent: inline(agent.agent ?? agent.source, limit: 20),
                status: agent.status,
                cwd: meta?.cwd,
                agentSessionId: meta?.agentSession,
                task: task,
                latest: latest,
                recentPrompts: allPrompts.map { inline($0, limit: 200) },
                contextExcerpt: excerpt
            )
        }
    }

    /// Deterministic compact fleet digest (NO volatile timestamp so `cmp -s` prevents duplicate injections).
    static func buildCompactFleetDigest(
        entries: [GlobalAgentFleetEntry],
        sourceName: String
    ) -> String {
        let working = entries.filter { ["working", "running", "active"].contains($0.status.lowercased()) }.count
        let attention = entries.filter { ["waiting", "approval", "blocked", "failed", "error"].contains($0.status.lowercased()) }.count
        let done = entries.filter { $0.status.lowercased() == "done" }.count

        var lines = [
            "[TermBridge Live Agent Fleet | source=\(sourceName) | total=\(entries.count) working=\(working) attention=\(attention) done=\(done)]"
        ]
        if entries.isEmpty {
            lines.append("(No active Agent sessions currently detected.)")
        } else {
            for (idx, item) in entries.prefix(32).enumerated() {
                let pane = item.paneId ?? item.sessionId
                var row = "\(idx + 1). [\(item.status)] \(pane) | ws=\(item.workspace) | \(item.agent) | dir=\(item.cwdShort)"
                if let task = item.task, !task.isEmpty {
                    row += " | task=\"\(task)\""
                }
                if let latest = item.latest, !latest.isEmpty {
                    row += " | latest=\"\(latest)\""
                }
                lines.append(row)
            }
            if entries.count > 32 {
                lines.append("... and \(entries.count - 32) more (see LIVE_FLEET.json or `herdr pane list`).")
            }
        }
        lines.append("Full excerpts: read LIVE_FLEET.json in workspace root.")
        lines.append("[/TermBridge Live Agent Fleet]")
        return lines.joined(separator: "\n")
    }

    /// Builds JSON bytes for Tier-2 `LIVE_FLEET.json` dossier.
    static func buildLiveFleetJSON(entries: [GlobalAgentFleetEntry], sourceName: String, now: Date = Date()) -> Data? {
        let iso = ISO8601DateFormatter()
        let payload: [String: Any] = [
            "updatedAt": iso.string(from: now),
            "source": sourceName,
            "count": entries.count,
            "agents": entries.map { e -> [String: Any] in
                var obj: [String: Any] = [
                    "sessionId": e.sessionId,
                    "workspace": e.workspace,
                    "displayName": e.displayName,
                    "agent": e.agent,
                    "status": e.status,
                ]
                if let paneId = e.paneId { obj["paneId"] = paneId }
                if let cwd = e.cwd { obj["cwd"] = cwd }
                if let agSession = e.agentSessionId { obj["agentSessionId"] = agSession }
                if let task = e.task { obj["task"] = task }
                if let latest = e.latest { obj["latest"] = latest }
                if !e.recentPrompts.isEmpty { obj["recentPrompts"] = e.recentPrompts }
                if let excerpt = e.contextExcerpt, !excerpt.isEmpty { obj["contextExcerpt"] = excerpt }
                return obj
            }
        ]
        return try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    }

    /// Filters out generic shell/launcher titles (`user@host:~`, `proxy && agy ...`) and keeps real task titles.
    static func cleanMeaningfulTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = inline(raw, limit: 100)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.contains("proxy &&") || lower.hasPrefix("agy ") || lower == "agy"
            || lower.hasPrefix("codex ") || lower == "codex"
            || lower.hasPrefix("claude ") || lower == "claude"
            || lower == "zsh" || lower == "bash" || lower == "fish"
            || trimmed.contains("@") && trimmed.contains(":~") {
            return nil
        }
        // Strip trailing " | repo-name" suffix when present (e.g. "清理磁盘 | canvas-three-gpu").
        if let pipeRange = trimmed.range(of: " | ") {
            let head = String(trimmed[..<pipeRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !head.isEmpty { return head }
        }
        return trimmed
    }

    /// Extracts user prompt lines (`> ...`) from cleaned terminal context while skipping TUI chrome.
    static func extractTerminalPrompts(from context: String) -> [String] {
        guard !context.isEmpty else { return [] }
        var prompts: [String] = []
        for rawLine in context.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("> ") || trimmed.hasPrefix("› ") else { continue }
            let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            guard body.count >= 2, !isTerminalChromeNoise(body) else { continue }
            if prompts.last != body { prompts.append(body) }
        }
        return prompts
    }

    /// Picks the latest non-noise progress/summary line from terminal context or preview.
    static func extractLatestProgress(context: String?, preview: String?, excluding task: String?) -> String? {
        if let context, !context.isEmpty {
            let lines = context.components(separatedBy: .newlines).reversed()
            for raw in lines {
                let candidate = cleanSubstantiveLine(raw)
                if let candidate, candidate != task {
                    return candidate
                }
            }
        }
        if let cleanedPreview = cleanSubstantiveLine(preview), cleanedPreview != task {
            return cleanedPreview
        }
        return nil
    }

    static func cleanSubstantiveLine(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let line = inline(raw, limit: 120)
        guard line.count >= 4, !isTerminalChromeNoise(line) else { return nil }
        return line
    }

    static func isTerminalChromeNoise(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.hasPrefix("worked for ") || lower.hasPrefix("thought for ")
            || lower.hasPrefix("ctx ") || lower.hasPrefix("auto mode:")
            || lower.hasPrefix("esc to ") || lower.hasPrefix("? for ")
            || lower.contains("shift+tab") || lower.contains("gemini-weekly")
            || lower.contains("for shortcuts") || lower.contains("tok/s")
            || lower.hasPrefix("press shift+tab") || lower.hasPrefix("auto is now")
            || lower.hasPrefix("(base) ") || lower.hasPrefix("antigravity cli ")
            || lower.hasPrefix("auto · gemini") || lower.hasPrefix("no recent summary") {
            return true
        }
        let strippedBox = line.trimmingCharacters(in: CharacterSet(charactersIn: "─━│┃╭╮╰╯·•>›% \t"))
        return strippedBox.count < 3
    }

    private static func inline(_ value: String, limit: Int) -> String {
        let clean = value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if clean.count <= limit { return clean }
        return String(clean.prefix(limit - 1)) + "…"
    }
}

/// Discovers local `agy` binary and constructs a clean, proxy-aware PTY environment.
enum GlobalAgentEnvironment {
    static func findAgyExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        let directCandidates = [
            "\(homeDirectory)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/usr/bin/agy",
        ]
        for path in directCandidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        if let envPath = environment["PATH"] {
            if let hit = CLIDiscovery.executables("agy", in: envPath).first {
                return hit
            }
        }
        return nil
    }

    static func preferredAgyModelSlug(
        from options: [GlobalAgentModelOption],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        let settingsURL = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".gemini/antigravity-cli/settings.json")
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let configured = json["model"] as? String else {
            return nil
        }
        let lowered = configured.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = options.first(where: { $0.slug.lowercased() == lowered || $0.displayName.lowercased() == lowered }) {
            return exact.slug
        }
        return nil
    }

    static func processEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        includeSystemProxy: Bool = true
    ) -> [String: String] {
        var env: [String: String] = [:]
        let allowlist = [
            "HOME", "USER", "LOGNAME", "TMPDIR", "SHELL", "LANG", "LC_ALL",
            "HERDR_SOCKET_PATH", "HERDR_CONFIG_PATH", "HERDR_SESSION",
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
            "http_proxy", "https_proxy", "all_proxy", "no_proxy",
        ]
        for key in allowlist {
            if let value = base[key], !value.isEmpty {
                env[key] = value
            }
        }
        if env["HOME"] == nil { env["HOME"] = homeDirectory }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        if let tbHerdr = base["TB_HERDR_SOCKET"], !tbHerdr.isEmpty {
            env["HERDR_SOCKET_PATH"] = tbHerdr
        }

        let extraBins = [
            "\(homeDirectory)/.termbridge/shims",
            "\(homeDirectory)/Library/pnpm/bin",
            "\(homeDirectory)/Library/pnpm",
            "\(homeDirectory)/.local/bin",
            "\(homeDirectory)/.npm-global/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        var pathParts: [String] = []
        for dir in extraBins + (base["PATH"]?.split(separator: ":").map(String.init) ?? []) {
            if !dir.isEmpty && !pathParts.contains(dir) { pathParts.append(dir) }
        }
        env["PATH"] = pathParts.joined(separator: ":")

        if includeSystemProxy && env["HTTPS_PROXY"] == nil && env["https_proxy"] == nil {
            if let proxyURL = systemProxyURL() {
                env["HTTP_PROXY"] = proxyURL
                env["HTTPS_PROXY"] = proxyURL
                env["http_proxy"] = proxyURL
                env["https_proxy"] = proxyURL
            }
        }
        return env
    }

    private static func systemProxyURL() -> String? {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        if let enabled = settings[kCFNetworkProxiesHTTPSEnable as String] as? Int, enabled == 1,
           let host = settings[kCFNetworkProxiesHTTPSProxy as String] as? String, !host.isEmpty,
           let port = settings[kCFNetworkProxiesHTTPSPort as String] as? Int, port > 0 {
            return "http://\(host):\(port)"
        }
        if let enabled = settings[kCFNetworkProxiesHTTPEnable as String] as? Int, enabled == 1,
           let host = settings[kCFNetworkProxiesHTTPProxy as String] as? String, !host.isEmpty,
           let port = settings[kCFNetworkProxiesHTTPPort as String] as? Int, port > 0 {
            return "http://\(host):\(port)"
        }
        return nil
    }
}
