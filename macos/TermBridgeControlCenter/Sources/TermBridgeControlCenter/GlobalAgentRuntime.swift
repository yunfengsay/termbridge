import AppKit
import Foundation
import SwiftTerm

struct GlobalAgentToolStep: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let stepIndex: Int
    let name: String
    var state: String
    var summary: String?
    var outputPreview: String?
    var error: String?
    var durationSeconds: Double?

    var isRunning: Bool { state.uppercased() != "DONE" }
    var isFailed: Bool { error != nil && !(error?.isEmpty ?? true) }
}

struct GlobalAgentAttachment: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    let path: String
    let fileName: String
    let isImage: Bool
    let byteCount: Int

    init(id: UUID = UUID(), path: String, fileName: String, isImage: Bool, byteCount: Int) {
        self.id = id
        self.path = path
        self.fileName = fileName
        self.isImage = isImage
        self.byteCount = byteCount
    }
}

struct GlobalAgentMessage: Identifiable, Equatable, Codable, Sendable {
    enum Role: String, Codable, Sendable {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    var text: String
    var createdAt: Date
    var modelLabel: String?
    var durationSeconds: Double?
    var isStreaming: Bool
    var isError: Bool
    var toolSteps: [GlobalAgentToolStep]
    var attachments: [GlobalAgentAttachment]

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        createdAt: Date = Date(),
        modelLabel: String? = nil,
        durationSeconds: Double? = nil,
        isStreaming: Bool = false,
        isError: Bool = false,
        toolSteps: [GlobalAgentToolStep] = [],
        attachments: [GlobalAgentAttachment] = []
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.modelLabel = modelLabel
        self.durationSeconds = durationSeconds
        self.isStreaming = isStreaming
        self.isError = isError
        self.toolSteps = toolSteps
        self.attachments = attachments
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, text, createdAt, modelLabel, durationSeconds, isStreaming, isError, toolSteps, attachments
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        role = try c.decode(Role.self, forKey: .role)
        text = try c.decode(String.self, forKey: .text)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        modelLabel = try c.decodeIfPresent(String.self, forKey: .modelLabel)
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        isStreaming = try c.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false
        isError = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        toolSteps = try c.decodeIfPresent([GlobalAgentToolStep].self, forKey: .toolSteps) ?? []
        attachments = try c.decodeIfPresent([GlobalAgentAttachment].self, forKey: .attachments) ?? []
    }
}

private struct PersistedGlobalAgentHistory: Codable {
    var conversationID: String?
    var modelSlug: String?
    var messages: [GlobalAgentMessage]
}

final class GlobalAgentTerminalView: LocalProcessTerminalView {
    var onRawOutput: ((String) -> Void)?

    override func dataReceived(slice: ArraySlice<UInt8>) {
        super.dataReceived(slice: slice)
        guard let onRawOutput, !slice.isEmpty else { return }
        let chunk = String(decoding: slice, as: UTF8.self)
        onRawOutput(chunk)
    }
}

/// Isolated model + permission state so switching them only re-renders their own menu label.
@MainActor
final class GlobalAgentModelState: ObservableObject {
    @Published var selectedModel: String
    @Published var availableModels: [GlobalAgentModelOption]
    @Published var permissionMode: GlobalAgentPermissionMode

    init(
        selectedModel: String,
        availableModels: [GlobalAgentModelOption] = GlobalAgentModelOption.curatedFallback,
        permissionMode: GlobalAgentPermissionMode = GlobalAgentPermissionMode.current
    ) {
        self.selectedModel = selectedModel
        self.availableModels = availableModels
        self.permissionMode = permissionMode
    }

    var selectedOption: GlobalAgentModelOption {
        availableModels.first { $0.slug == selectedModel }
            ?? GlobalAgentModelOption(slug: selectedModel, displayName: selectedModel)
    }
}

/// Pending follow-up message queued while `GlobalAgentRuntime` is streaming an active turn.
struct GlobalAgentQueuedTurn: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    let displayText: String
    let attachments: [GlobalAgentAttachment]
    let enqueuedAt: Date

    init(
        id: UUID = UUID(),
        text: String,
        displayText: String,
        attachments: [GlobalAgentAttachment] = [],
        enqueuedAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.displayText = displayText
        self.attachments = attachments
        self.enqueuedAt = enqueuedAt
    }
}

/// Snapshot of live multi-host fleet & recent cross-device events passed when dispatching a turn.
struct GlobalAgentTurnContext: Sendable {
    let agents: [AgentRecord]
    let sourceName: String
    let isRemoteHost: Bool
    let remoteHostID: String?
    let otherHostsDigest: String?
    let recentEventsDigest: String?
    let recentEventsFingerprint: String?
    let recentEventsJSONData: Data?

    init(
        agents: [AgentRecord],
        sourceName: String,
        isRemoteHost: Bool = false,
        remoteHostID: String? = nil,
        otherHostsDigest: String? = nil,
        recentEventsDigest: String? = nil,
        recentEventsFingerprint: String? = nil,
        recentEventsJSONData: Data? = nil
    ) {
        self.agents = agents
        self.sourceName = sourceName
        self.isRemoteHost = isRemoteHost
        self.remoteHostID = remoteHostID
        self.otherHostsDigest = otherHostsDigest
        self.recentEventsDigest = recentEventsDigest
        self.recentEventsFingerprint = recentEventsFingerprint
        self.recentEventsJSONData = recentEventsJSONData
    }
}

/// Isolated queued-turns state so queue strip updates do not re-render unrelated composer/model controls.
@MainActor
final class GlobalAgentQueueState: ObservableObject {
    @Published var items: [GlobalAgentQueuedTurn] = []
    @Published var isPaused: Bool = false

    var isEmpty: Bool { items.isEmpty }
}

/// Coarse drawer-presence & streaming-mode signal so the HUD root and composer placeholder
/// never re-evaluate on streaming text deltas or model switches.
@MainActor
final class GlobalAgentDrawerSignal: ObservableObject {
    @Published fileprivate(set) var hasContent = false
    @Published fileprivate(set) var hasGate = false
    @Published fileprivate(set) var isStreaming = false
    @Published fileprivate(set) var hasBackgroundTaskRunning = false
    @Published fileprivate(set) var hasUnreadReply = false
}

/// Manages a real interactive `agy` CLI inside a macOS PTY (`SwiftTerm.LocalProcessTerminalView`),
/// paired with official Antigravity Hooks (`.agents/hooks.json`), two-tier live fleet enrichment
/// (`herdr api snapshot` + `~/.termbridge/context.json` → `LIVE_FLEET.json`), and authoritative
/// `transcript.jsonl` decoding — zero `stream-json`, zero `--print`, zero `acp`.
@MainActor
final class GlobalAgentRuntime: NSObject, ObservableObject, @preconcurrency LocalProcessTerminalViewDelegate {
    static let modelDefaultsKey = "globalAgent.selectedModel"

    let modelState: GlobalAgentModelState
    let drawerSignal = GlobalAgentDrawerSignal()
    let queueState = GlobalAgentQueueState()
    var contextProvider: (() -> GlobalAgentTurnContext)?
    var onBackgroundReplyCompleted: ((GlobalAgentMessage) -> Void)?

    @Published private(set) var messages: [GlobalAgentMessage] = [] {
        didSet { updateDrawerSignal() }
    }
    @Published private(set) var isStreaming = false {
        didSet {
            if drawerSignal.isStreaming != isStreaming {
                drawerSignal.isStreaming = isStreaming
            }
        }
    }
    @Published private(set) var hasBackgroundTaskRunning = false {
        didSet {
            if drawerSignal.hasBackgroundTaskRunning != hasBackgroundTaskRunning {
                drawerSignal.hasBackgroundTaskRunning = hasBackgroundTaskRunning
            }
        }
    }
    @Published private(set) var hasUnreadReply = false {
        didSet {
            if drawerSignal.hasUnreadReply != hasUnreadReply {
                drawerSignal.hasUnreadReply = hasUnreadReply
            }
        }
    }
    @Published private(set) var activeStatusText: String?
    @Published private(set) var conversationID: String?
    @Published private(set) var cliPath: String?
    @Published private(set) var lastError: String? {
        didSet { updateDrawerSignal() }
    }
    @Published private(set) var interactiveGatePrompt: String? {
        didSet { updateDrawerSignal() }
    }
    @Published private(set) var terminalRunning = false

    var selectedModel: String { modelState.selectedModel }
    var availableModels: [GlobalAgentModelOption] { modelState.availableModels }
    var permissionMode: GlobalAgentPermissionMode { modelState.permissionMode }
    var cliAvailable: Bool { cliPath != nil }
    var selectedModelOption: GlobalAgentModelOption { modelState.selectedOption }

    private func updateDrawerSignal() {
        let nextContent = !messages.isEmpty || lastError != nil || interactiveGatePrompt != nil
        if drawerSignal.hasContent != nextContent { drawerSignal.hasContent = nextContent }
        let nextGate = interactiveGatePrompt != nil
        if drawerSignal.hasGate != nextGate { drawerSignal.hasGate = nextGate }
    }

    private(set) lazy var terminalView: GlobalAgentTerminalView = {
        let view = GlobalAgentTerminalView(frame: NSRect(x: 0, y: 0, width: 520, height: 300))
        view.processDelegate = self
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.nativeBackgroundColor = NSColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
        view.nativeForegroundColor = NSColor(red: 0.90, green: 0.93, blue: 0.97, alpha: 1.0)
        view.onRawOutput = { [weak self] chunk in
            Task { @MainActor [weak self] in
                self?.inspectInteractiveStream(chunk)
            }
        }
        return view
    }()

    private let historyURL: URL?
    private let workspaceURL: URL
    private let contextURL: URL
    private let enableSubprocess: Bool
    private let ioQueue = DispatchQueue(label: "termbridge.global-agent.pty-io", qos: .userInitiated)

    private var hookEventsURL: URL?
    private var transcriptPath: String?
    private var hookByteOffset: UInt64 = 0
    private var pollInFlight = false
    private var lastTranscriptPath: String?
    private var lastTranscriptSize: UInt64 = 0
    private var lastTranscriptMtime: TimeInterval = 0
    private var turnStartStepIndex: Int = -1
    private var lastSyncedMaxStepIndex: Int = -1
    private var activeTurnIsReactive = false
    private var turnStartedAt: Date?
    private var toolStartTimes: [Int: Date] = [:]
    private var activeAssistantID: UUID?
    private var pendingPrompt: String?
    private var hasSentInitialContext = false
    private var lastSentFleetDigest: String?
    private var lastSentEventsFingerprint: String?
    private var isSteering = false
    private var activeTurnUserSnippet: String?
    private var turnCommittedReplyText = ""
    private var turnBaselineViewport = ""
    private var lastViewportSnapshot = ""
    private var sawCurrentTurnHookEvent = false
    private var invocationInFlight = false
    private var invocationSawToolCall = false
    private var pureTextPostInvocationAt: Date?
    private var transcriptCompletedSince: Date?
    private var ptyIdleSince: Date?
    private var lastTranscriptDiscoveryAt = Date.distantPast
    private var ptyReadyForInput = false
    private var trustConfirmed = false
    private var ptyModel: String?
    private var ptyPermissionMode: GlobalAgentPermissionMode?
    private var ptyPreTrustBuffer = ""
    private var pollTimer: Timer?
    private var hasRefreshedModels = false
    private var sessionGeneration: UInt64 = 0

    init(
        enableSubprocess: Bool = true,
        historyURL: URL? = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".termbridge/global-agent-history.json"),
        workspaceURL: URL = GlobalAgentWorkspaceHooks.defaultWorkspaceURL(),
        contextURL: URL = ProcessInfo.processInfo.environment["TB_CONTEXT_STATE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".termbridge/context.json"),
        initialMessages: [GlobalAgentMessage]? = nil
    ) {
        self.enableSubprocess = enableSubprocess
        self.historyURL = historyURL
        self.workspaceURL = workspaceURL
        self.contextURL = contextURL
        let savedModel = UserDefaults.standard.string(forKey: Self.modelDefaultsKey)
        let preferred = savedModel
            ?? GlobalAgentEnvironment.preferredAgyModelSlug(from: GlobalAgentModelOption.curatedFallback)
            ?? GlobalAgentModelOption.defaultModelSlug
        self.modelState = GlobalAgentModelState(
            selectedModel: preferred,
            permissionMode: GlobalAgentPermissionMode.current
        )
        self.cliPath = enableSubprocess ? GlobalAgentEnvironment.findAgyExecutable() : "/usr/local/bin/agy"
        super.init()

        if let initialMessages {
            self.messages = initialMessages
        } else if enableSubprocess {
            loadHistory()
        }
        updateDrawerSignal()
    }

    func refreshEnvironmentIfNeeded() {
        guard enableSubprocess else { return }
        if cliPath == nil {
            cliPath = GlobalAgentEnvironment.findAgyExecutable()
        }
        guard !hasRefreshedModels, let agyPath = cliPath else { return }
        hasRefreshedModels = true
        let env = GlobalAgentEnvironment.processEnvironment()
        Task.detached(priority: .utility) {
            let discovered = Self.fetchModels(agyPath: agyPath, environment: env)
            guard !discovered.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.modelState.availableModels = discovered
                if !discovered.contains(where: { $0.slug == self.modelState.selectedModel }) {
                    if let preferred = GlobalAgentEnvironment.preferredAgyModelSlug(from: discovered) {
                        self.modelState.selectedModel = preferred
                    } else if let first = discovered.first {
                        self.modelState.selectedModel = first.slug
                    }
                }
            }
        }
    }

    func selectModel(_ slug: String) {
        guard slug != modelState.selectedModel else { return }
        modelState.selectedModel = slug
        UserDefaults.standard.set(slug, forKey: Self.modelDefaultsKey)
        if !isStreaming && terminalRunning {
            stopPTY(clearConversation: false)
        }
        saveHistory()
    }

    func setPermissionMode(_ mode: GlobalAgentPermissionMode) {
        guard mode != modelState.permissionMode else { return }
        modelState.permissionMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: GlobalAgentPermissionMode.defaultsKey)
        if !isStreaming && terminalRunning {
            stopPTY(clearConversation: false)
        }
    }

    func newConversation() {
        stopPTY(clearConversation: true)
        messages = []
        lastError = nil
        interactiveGatePrompt = nil
        activeStatusText = nil
        isStreaming = false
        hasBackgroundTaskRunning = false
        hasUnreadReply = false
        activeTurnIsReactive = false
        activeAssistantID = nil
        pendingPrompt = nil
        hasSentInitialContext = false
        lastSentFleetDigest = nil
        lastSentEventsFingerprint = nil
        isSteering = false
        queueState.items = []
        queueState.isPaused = false
        activeTurnUserSnippet = nil
        turnCommittedReplyText = ""
        turnBaselineViewport = ""
        lastViewportSnapshot = ""
        sawCurrentTurnHookEvent = false
        invocationInFlight = false
        invocationSawToolCall = false
        pureTextPostInvocationAt = nil
        transcriptCompletedSince = nil
        ptyIdleSince = nil
        transcriptPath = nil
        lastTranscriptPath = nil
        lastTranscriptSize = 0
        lastTranscriptMtime = 0
        turnStartStepIndex = -1
        lastSyncedMaxStepIndex = -1
        saveHistory()
    }

    func markRepliesRead() {
        if hasUnreadReply {
            hasUnreadReply = false
        }
    }

    func ensureInteractiveTerminalStarted() {
        guard enableSubprocess else { return }
        if cliPath == nil { cliPath = GlobalAgentEnvironment.findAgyExecutable() }
        guard let agyPath = cliPath else {
            lastError = "未检测到本机 agy CLI。请先安装 Antigravity CLI 并完成登录。"
            return
        }
        if terminalRunning && ptyModel == selectedModel && ptyPermissionMode == permissionMode { return }
        do {
            try startInteractivePTY(agyPath: agyPath)
        } catch {
            lastError = "启动交互式 Agy PTY 失败：\(error.localizedDescription)"
        }
    }

    /// Stages pasted/dropped images or files inside the isolated Agy workspace `.attachments/`
    /// directory so the interactive `agy` CLI can inspect them natively with `read_file`.
    nonisolated static func stageAttachments(
        _ sources: [TerminalImageSource],
        in workspaceURL: URL = GlobalAgentWorkspaceHooks.defaultWorkspaceURL()
    ) throws -> [GlobalAgentAttachment] {
        let root = workspaceURL.appendingPathComponent(".attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var staged: [GlobalAgentAttachment] = []
        for source in sources {
            let encoded = try TerminalImage.encode(source)
            let isImage = encoded.mime.hasPrefix("image/")
            let savedPath: String
            let displayName: String
            if isImage {
                savedPath = try encoded.saveLocal(root: root)
                if case .file(let url) = source {
                    displayName = url.lastPathComponent
                } else {
                    displayName = URL(fileURLWithPath: savedPath).lastPathComponent
                }
            } else {
                let rawName = encoded.fileName ?? "attachment.bin"
                let safeName = rawName.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
                let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let fileURL = dir.appendingPathComponent(safeName.isEmpty ? "attachment.bin" : safeName)
                try encoded.data.write(to: fileURL, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                savedPath = fileURL.path
                displayName = safeName
            }
            staged.append(GlobalAgentAttachment(
                path: savedPath,
                fileName: displayName,
                isImage: isImage,
                byteCount: encoded.data.count
            ))
        }
        return staged
    }

    static func composePromptWithAttachments(text: String, attachments: [GlobalAgentAttachment]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !attachments.isEmpty else { return trimmed }
        let base: String
        if !trimmed.isEmpty {
            base = trimmed
        } else if attachments.allSatisfy(\.isImage) {
            base = attachments.count == 1 ? "请查看并分析这张图片。" : "请查看并分析这 \(attachments.count) 张图片。"
        } else {
            base = "请查看并分析附带的文件。"
        }
        let refs = attachments.map { "- \($0.path) (\($0.fileName))" }.joined(separator: "\n")
        return "\(base)\n\n[本地附件 - 请直接调用 read_file 查看]\n\(refs)"
    }

    var attachmentsWorkspaceURL: URL { workspaceURL }

    /// Submits a message immediately when idle, or enqueues it cleanly when streaming.
    /// Returns `true` ONLY if accepted (caller must NOT clear draft text unless `true`).
    @discardableResult
    func submitOrEnqueue(
        _ rawText: String,
        attachments: [GlobalAgentAttachment] = [],
        context: GlobalAgentTurnContext
    ) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return false }

        if isStreaming {
            let displayText = Self.displayText(for: trimmed, attachments: attachments)
            let queued = GlobalAgentQueuedTurn(
                text: trimmed,
                displayText: displayText,
                attachments: attachments
            )
            queueState.items.append(queued)
            queueState.isPaused = false
            return true
        }

        return startTurn(
            trimmed: trimmed,
            attachments: attachments,
            context: context
        )
    }

    /// Immediately steers/interrupts the active turn (Cmd+Enter or "[立即插队]") and dispatches
    /// the new prompt in the SAME `agy` session without losing prior conversation context.
    /// Returns `true` ONLY if accepted (caller must NOT clear draft text unless `true`).
    @discardableResult
    func steerNow(
        _ rawText: String,
        attachments: [GlobalAgentAttachment] = [],
        context: GlobalAgentTurnContext
    ) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return false }

        if !isStreaming {
            return startTurn(trimmed: trimmed, attachments: attachments, context: context)
        }
        guard !isSteering else { return false }

        let displayText = Self.displayText(for: trimmed, attachments: attachments)
        let queued = GlobalAgentQueuedTurn(
            text: trimmed,
            displayText: displayText,
            attachments: attachments
        )
        queueState.items.insert(queued, at: 0)
        queueState.isPaused = false
        interruptAndDispatchNext(context: context)
        return true
    }

    /// Promotes an existing queued item to index 0 and interrupts the current turn immediately.
    func steerQueuedItem(id: UUID, context: GlobalAgentTurnContext? = nil) {
        guard let idx = queueState.items.firstIndex(where: { $0.id == id }) else { return }
        let item = queueState.items.remove(at: idx)
        queueState.items.insert(item, at: 0)
        queueState.isPaused = false

        let resolvedContext = context ?? contextProvider?() ?? GlobalAgentTurnContext(agents: [], sourceName: "本机")
        if isStreaming {
            guard !isSteering else { return }
            interruptAndDispatchNext(context: resolvedContext)
        } else {
            dequeueAndDispatchNextIfReady(context: resolvedContext)
        }
    }

    @discardableResult
    func removeQueuedItem(id: UUID) -> GlobalAgentQueuedTurn? {
        guard let idx = queueState.items.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = queueState.items.remove(at: idx)
        if queueState.items.isEmpty {
            queueState.isPaused = false
        }
        return removed
    }

    func clearQueue() {
        queueState.items.removeAll()
        queueState.isPaused = false
    }

    func resumeQueue(context: GlobalAgentTurnContext? = nil) {
        queueState.isPaused = false
        guard !isStreaming else { return }
        let resolved = context ?? contextProvider?() ?? GlobalAgentTurnContext(agents: [], sourceName: "本机")
        dequeueAndDispatchNextIfReady(context: resolved)
    }

    func send(
        _ rawText: String,
        attachments: [GlobalAgentAttachment] = [],
        agents: [AgentRecord],
        sourceName: String,
        isRemoteHost: Bool = false,
        remoteHostID: String? = nil
    ) {
        let context = GlobalAgentTurnContext(
            agents: agents,
            sourceName: sourceName,
            isRemoteHost: isRemoteHost,
            remoteHostID: remoteHostID
        )
        _ = submitOrEnqueue(rawText, attachments: attachments, context: context)
    }

    private static func displayText(for trimmed: String, attachments: [GlobalAgentAttachment]) -> String {
        if !trimmed.isEmpty { return trimmed }
        return attachments.allSatisfy(\.isImage)
            ? "（发送了 \(attachments.count) 张图片）"
            : "（发送了 \(attachments.count) 个附件）"
    }

    @discardableResult
    private func startTurn(
        trimmed: String,
        attachments: [GlobalAgentAttachment],
        context: GlobalAgentTurnContext
    ) -> Bool {
        guard (!trimmed.isEmpty || !attachments.isEmpty), !isStreaming else { return false }

        let displayText = Self.displayText(for: trimmed, attachments: attachments)
        let basePrompt = Self.composePromptWithAttachments(text: trimmed, attachments: attachments)

        if !enableSubprocess {
            // Deterministic in-memory turn transition for unit tests without spawning a live PTY.
            let userMsg = GlobalAgentMessage(role: .user, text: displayText, attachments: attachments)
            let assistantMsg = GlobalAgentMessage(
                role: .assistant,
                text: "",
                modelLabel: selectedModelOption.shortLabel,
                isStreaming: true
            )
            messages.append(userMsg)
            messages.append(assistantMsg)
            activeAssistantID = assistantMsg.id
            turnStartedAt = Date()
            isStreaming = true
            activeStatusText = "思考中…"
            return true
        }

        if cliPath == nil { cliPath = GlobalAgentEnvironment.findAgyExecutable() }
        guard let agyPath = cliPath else {
            lastError = "未检测到本机 agy CLI。请先安装 Antigravity CLI 并完成登录。"
            return false
        }

        lastError = nil
        let userMsg = GlobalAgentMessage(role: .user, text: displayText, attachments: attachments)
        let assistantMsg = GlobalAgentMessage(
            role: .assistant,
            text: "",
            modelLabel: selectedModelOption.shortLabel,
            isStreaming: true
        )
        messages.append(userMsg)
        messages.append(assistantMsg)
        activeAssistantID = assistantMsg.id
        activeTurnIsReactive = false
        turnStartedAt = Date()
        toolStartTimes = [:]
        turnCommittedReplyText = ""
        lastViewportSnapshot = ""
        sawCurrentTurnHookEvent = false
        invocationInFlight = false
        invocationSawToolCall = false
        pureTextPostInvocationAt = nil
        transcriptCompletedSince = nil
        ptyIdleSince = nil
        lastTranscriptDiscoveryAt = .distantPast
        lastTranscriptSize = 0
        lastTranscriptMtime = 0
        activeTurnUserSnippet = String((trimmed.isEmpty ? basePrompt : trimmed).prefix(48))
        isStreaming = true
        activeStatusText = terminalRunning ? "整理上下文…" : "正在启动交互式 Agy…"

        do {
            let needsRestart = !terminalRunning || ptyModel != selectedModel || ptyPermissionMode != permissionMode
            if needsRestart {
                try startInteractivePTY(agyPath: agyPath)
            }
            if transcriptPath == nil, let cid = conversationID {
                transcriptPath = Self.resolveTranscriptPath(forConversationID: cid)
            }
            refreshTranscriptBaseline()
            turnBaselineViewport = captureViewportLines().joined(separator: "\n")

            let gen = sessionGeneration
            let workspace = workspaceURL
            let ctxURL = contextURL
            let includeFullPlaybook = !hasSentInitialContext
            let previousDigest = lastSentFleetDigest
            let previousEventsFP = lastSentEventsFingerprint
            let agents = context.agents
            let sourceName = context.sourceName
            let isRemoteHost = context.isRemoteHost
            let remoteHostID = context.remoteHostID
            let otherHostsDigest = context.otherHostsDigest
            let recentEventsDigest = context.recentEventsDigest
            let recentEventsFP = context.recentEventsFingerprint
            let recentEventsJSON = context.recentEventsJSONData

            // Build enriched fleet context off the main thread (<20ms) and attach directly inside the User Prompt.
            ioQueue.async { [weak self] in
                // Only merge local Herdr & local context.json when targeting the local Host;
                // when connected to a remote Host, `agents` already carries the remote Host's live records.
                let herdrData = isRemoteHost ? nil : (try? HerdrTerminalIdentity.rawSnapshotData())
                let ctxData = isRemoteHost ? nil : (try? Data(contentsOf: ctxURL))
                let enriched = GlobalAgentContextBuilder.enrichFleet(
                    agents: agents,
                    herdrSnapshotData: herdrData,
                    contextJSONData: ctxData
                )
                let compactDigest = GlobalAgentContextBuilder.buildCompactFleetDigest(
                    entries: enriched,
                    sourceName: sourceName
                )
                if let liveJSON = GlobalAgentContextBuilder.buildLiveFleetJSON(entries: enriched, sourceName: sourceName) {
                    let dossierURL = workspace.appendingPathComponent("LIVE_FLEET.json")
                    try? liveJSON.write(to: dossierURL, options: .atomic)
                }
                if let recentEventsJSON {
                    let eventsURL = workspace.appendingPathComponent("RECENT_EVENTS.json")
                    try? recentEventsJSON.write(to: eventsURL, options: .atomic)
                }
                let digestChanged = (previousDigest != compactDigest)
                let eventsChanged = (recentEventsFP != nil && recentEventsFP != previousEventsFP)
                let composedPrompt = GlobalAgentContextBuilder.composeUserTurnPrompt(
                    userPrompt: basePrompt,
                    compactFleetDigest: compactDigest,
                    sourceName: sourceName,
                    isRemoteHost: isRemoteHost,
                    remoteHostID: remoteHostID,
                    includeFullPlaybook: includeFullPlaybook,
                    fleetDigestChanged: digestChanged,
                    otherHostsDigest: otherHostsDigest,
                    recentEventsDigest: recentEventsDigest,
                    eventsChanged: eventsChanged
                )
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == gen else { return }
                    self.pendingPrompt = composedPrompt
                    self.hasSentInitialContext = true
                    self.lastSentFleetDigest = compactDigest
                    if let recentEventsFP {
                        self.lastSentEventsFingerprint = recentEventsFP
                    }
                    if self.ptyReadyForInput && self.interactiveGatePrompt == nil {
                        self.flushPendingPromptToPTY()
                    }
                }
            }
            return true
        } catch {
            failActiveTurn("启动交互式 Agy 失败：\(error.localizedDescription)")
            return false
        }
    }

    private func interruptAndDispatchNext(context: GlobalAgentTurnContext) {
        isSteering = true
        let gen = sessionGeneration
        interruptActiveTurn(placeholderIfEmpty: "（已中断，切换至插队指令）", pauseQueue: false)
        if !enableSubprocess {
            isSteering = false
            dequeueAndDispatchNextIfReady(context: context)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            guard let self else { return }
            self.isSteering = false
            guard self.sessionGeneration == gen, !self.isStreaming, !self.queueState.isPaused else { return }
            let freshContext = self.contextProvider?() ?? context
            self.dequeueAndDispatchNextIfReady(context: freshContext)
        }
    }

    private func interruptActiveTurn(placeholderIfEmpty: String, pauseQueue: Bool) {
        pendingPrompt = nil
        if terminalRunning {
            terminalView.send(txt: "\u{1B}")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self, self.terminalRunning else { return }
                self.terminalView.send(txt: "\u{03}")
            }
        }
        if let id = activeAssistantID, let idx = messages.firstIndex(where: { $0.id == id }) {
            messages[idx].isStreaming = false
            if messages[idx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                messages[idx].text = placeholderIfEmpty
            }
            for stepIdx in messages[idx].toolSteps.indices where messages[idx].toolSteps[stepIdx].isRunning {
                messages[idx].toolSteps[stepIdx].state = "DONE"
            }
        }
        invocationInFlight = false
        invocationSawToolCall = false
        pureTextPostInvocationAt = nil
        transcriptCompletedSince = nil
        ptyIdleSince = nil
        isStreaming = false
        hasBackgroundTaskRunning = false
        activeTurnIsReactive = false
        activeStatusText = nil
        activeAssistantID = nil
        advanceSyncedTranscriptWatermark()
        if pauseQueue && !queueState.items.isEmpty {
            queueState.isPaused = true
        }
        saveHistory()
    }

    private func dequeueAndDispatchNextIfReady(context: GlobalAgentTurnContext? = nil) {
        guard !isStreaming, !queueState.isPaused, !queueState.items.isEmpty else { return }
        let next = queueState.items.removeFirst()
        let resolved = context ?? contextProvider?() ?? GlobalAgentTurnContext(agents: [], sourceName: "本机")
        _ = startTurn(trimmed: next.text, attachments: next.attachments, context: resolved)
    }

    func stop() {
        guard isStreaming else { return }
        interruptActiveTurn(placeholderIfEmpty: "（已停止生成）", pauseQueue: true)
    }

    /// Test helper to finish an in-memory streaming turn cleanly and exercise FIFO queue draining.
    func debugCompleteActiveTurn(replyText: String = "完成") {
        guard isStreaming else { return }
        turnCommittedReplyText = replyText
        finalizeActiveTurn(reason: nil, error: nil)
    }

    /// Test helpers for deterministic hook / reactive-wakeup verification.
    func debugSetTranscriptPath(_ path: String?) {
        transcriptPath = path
    }

    func debugApplyHookEvent(_ event: GlobalAgentHookEvent) {
        applyHookEvent(event)
    }

    func debugSetMessages(_ items: [GlobalAgentMessage]) {
        messages = items
    }

    func shutdown() {
        stopPTY(clearConversation: false)
        saveHistory()
    }

    // MARK: - Interactive PTY Lifecycle

    private func startInteractivePTY(agyPath: String) throws {
        stopPTY(clearConversation: false)

        try GlobalAgentWorkspaceHooks.ensureInstalled(in: workspaceURL)

        sessionGeneration &+= 1
        let runToken = UUID().uuidString
        let tmpDir = FileManager.default.temporaryDirectory
        let eventsURL = tmpDir.appendingPathComponent("tb-global-hooks-\(runToken).jsonl")
        FileManager.default.createFile(atPath: eventsURL.path, contents: Data(), attributes: [.posixPermissions: 0o600])

        self.hookEventsURL = eventsURL
        self.hookByteOffset = 0
        self.pollInFlight = false
        self.ptyPreTrustBuffer = ""
        self.ptyReadyForInput = false
        self.trustConfirmed = GlobalAgentWorkspaceHooks.isWorkspaceTrusted(workspaceURL)
        self.interactiveGatePrompt = nil

        var env = GlobalAgentEnvironment.processEnvironment()
        env["TB_GLOBAL_HOOK_EVENTS"] = eventsURL.path
        env["TB_GLOBAL_PRETOOL_DECISION"] = permissionMode.preToolHookDecision

        var args = permissionMode.cliArguments + ["--model", selectedModel]
        if let cid = conversationID, !cid.isEmpty {
            args.append(contentsOf: ["--conversation", cid])
        }

        let envStrings = env.map { "\($0.key)=\($0.value)" }
        terminalView.startProcess(
            executable: agyPath,
            args: args,
            environment: envStrings,
            currentDirectory: workspaceURL.path
        )
        guard terminalView.process.running else {
            throw NSError(domain: "GlobalAgentPTY", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法启动本机 agy PTY 进程"])
        }
        terminalRunning = true
        ptyModel = selectedModel
        ptyPermissionMode = permissionMode
        startPollingHookAndTranscript()
    }

    private func stopPTY(clearConversation: Bool) {
        sessionGeneration &+= 1
        pollTimer?.invalidate()
        pollTimer = nil
        ptyReadyForInput = false
        trustConfirmed = false
        ptyModel = nil
        ptyPermissionMode = nil
        ptyPreTrustBuffer = ""
        interactiveGatePrompt = nil
        if terminalRunning {
            let pid = terminalView.process.shellPid
            if pid > 0 {
                kill(pid, SIGTERM)
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                    if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
                }
            }
            terminalRunning = false
        }
        if let hookEventsURL {
            try? FileManager.default.removeItem(at: hookEventsURL)
        }
        hookEventsURL = nil
        hookByteOffset = 0
        pollInFlight = false
        hasBackgroundTaskRunning = false
        activeTurnIsReactive = false
        if clearConversation {
            conversationID = nil
            transcriptPath = nil
            lastTranscriptPath = nil
            lastTranscriptSize = 0
            lastTranscriptMtime = 0
            lastSyncedMaxStepIndex = -1
        }
    }

    /// Inspects PTY chunks ONLY until the interactive TUI is confirmed ready, preventing
    /// stale startup trust text from ever re-triggering on later turns.
    func inspectInteractiveStream(_ chunk: String) {
        guard !ptyReadyForInput else { return }
        let stripped = stripANSI(chunk)
        guard !stripped.isEmpty else { return }
        ptyPreTrustBuffer = String((ptyPreTrustBuffer + stripped).suffix(3000))

        let readySignals = ["for shortcuts", "shift+tab", "ctx ", "Auto mode:", "Ask anything", "/help", "Esc to dismiss", "accept-edits"]
        let lastTrustIdx = ptyPreTrustBuffer.range(of: "Do you trust the contents of this project?", options: .backwards)?.upperBound
        let hasReadyAfterTrust = readySignals.contains { sig in
            guard let range = ptyPreTrustBuffer.range(of: sig, options: .backwards) else { return false }
            if let lastTrustIdx { return range.lowerBound > lastTrustIdx }
            return true
        }

        if hasReadyAfterTrust {
            markPTYReady()
            return
        }

        if trustConfirmed && ptyPreTrustBuffer.contains("Antigravity CLI") {
            let gen = sessionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self, self.sessionGeneration == gen, !self.ptyReadyForInput, self.interactiveGatePrompt == nil else { return }
                self.markPTYReady()
            }
            return
        }

        if !trustConfirmed && lastTrustIdx != nil {
            interactiveGatePrompt = "首次使用需要在「终端」里按 Enter 确认信任工作区，确认后将自动继续。"
            activeStatusText = "等待信任确认…"
            return
        }

        if ptyPreTrustBuffer.contains("You are currently not signed in") && !ptyPreTrustBuffer.contains("Antigravity CLI") {
            interactiveGatePrompt = "Agy 尚未登录，请切到「终端」完成登录认证。"
            activeStatusText = "等待登录…"
        }
    }

    private func markPTYReady() {
        trustConfirmed = true
        ptyReadyForInput = true
        ptyPreTrustBuffer = ""
        interactiveGatePrompt = nil
        if pendingPrompt != nil {
            let gen = sessionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
                guard let self, self.sessionGeneration == gen else { return }
                self.flushPendingPromptToPTY()
            }
        }
    }

    private func flushPendingPromptToPTY() {
        guard terminalRunning, let text = pendingPrompt else { return }
        pendingPrompt = nil
        activeStatusText = "思考中…"
        let pasted = "\u{1B}[200~" + text + "\u{1B}[201~"
        terminalView.send(txt: pasted)
        let gen = sessionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.sessionGeneration == gen, self.terminalRunning else { return }
            self.terminalView.send(txt: "\r")
        }
    }

    // MARK: - Hook Event & Transcript Polling

    private func startPollingHookAndTranscript() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollEventsAndTranscript()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    /// Reads the LIVE bottom `rows` lines of the terminal buffer, independent of whether the user
    /// scrolled up in the embedded Terminal tab (`buffer.yDisp < yBase`).
    private func captureViewportLines() -> [String] {
        guard terminalRunning else { return [] }
        return Self.captureLiveBottomLines(from: terminalView.getTerminal())
    }

    static func captureLiveBottomLines(from terminal: Terminal) -> [String] {
        let rows = terminal.rows
        guard rows > 0 else { return [] }

        // Probe from current yDisp + rows to the true tail of buffer.lines so user scrollback
        // never hides the live bottom prompt / spinner.
        var totalLines = max(rows, terminal.buffer.yDisp + rows)
        if terminal.bufferLine(atRow: totalLines) != nil {
            var step = 1
            while terminal.bufferLine(atRow: totalLines + step) != nil {
                totalLines += step
                step *= 2
            }
            var low = totalLines
            var high = totalLines + step
            while low + 1 < high {
                let mid = (low + high) / 2
                if terminal.bufferLine(atRow: mid) != nil {
                    low = mid
                } else {
                    high = mid
                }
            }
            totalLines = low + 1
        } else {
            while totalLines > 0 && terminal.bufferLine(atRow: totalLines - 1) == nil {
                totalLines -= 1
            }
        }

        let startRow = max(0, totalLines - rows)
        var lines: [String] = []
        lines.reserveCapacity(rows)
        for row in startRow..<totalLines {
            let line = terminal.bufferLine(atRow: row)?.translateToString(
                trimRight: true,
                skipNullCellsFollowingWide: true,
                characterProvider: { cell in
                    let ch = cell.getCharacter()
                    return (ch == "\u{0000}" || ch == "\u{FFFD}") ? " " : ch
                }
            ) ?? ""
            lines.append(line)
        }
        return lines
    }

    private func pollEventsAndTranscript() {
        guard let hookEventsURL else { return }
        let streaming = isStreaming
        // Stream live prose / activity & evaluate defense-in-depth completion on every tick,
        // independent of background file I/O completion.
        if streaming && ptyReadyForInput && interactiveGatePrompt == nil {
            refreshLivePTYPreview()
        }

        // Prevent overlapping ioQueue reads that could read stale hook offsets or reorder MainActor updates.
        guard !pollInFlight else { return }
        pollInFlight = true

        let byteOffset = hookByteOffset
        let currentTranscript = transcriptPath
        let watchBackgroundTranscript = !streaming && hasBackgroundTaskRunning
        let prevPath = lastTranscriptPath
        let prevSize = lastTranscriptSize
        let prevMtime = lastTranscriptMtime
        let gen = sessionGeneration
        let startedAt = turnStartedAt
        let userSnippet = activeTurnUserSnippet
        let shouldDiscoverTranscript: Bool
        if streaming && currentTranscript == nil,
           let startedAt,
           Date().timeIntervalSince(startedAt) >= 1.0,
           Date().timeIntervalSince(lastTranscriptDiscoveryAt) >= 1.5 {
            lastTranscriptDiscoveryAt = Date()
            shouldDiscoverTranscript = true
        } else {
            shouldDiscoverTranscript = false
        }

        ioQueue.async { [weak self] in
            let hookRead = GlobalAgentHookParser.readCompleteLines(from: hookEventsURL, startingAt: byteOffset)
            var discoveredTranscript: (cid: String, path: String)?
            if shouldDiscoverTranscript, let startedAt, let userSnippet, !userSnippet.isEmpty {
                discoveredTranscript = Self.discoverTranscriptForCurrentTurn(since: startedAt, matchingSnippet: userSnippet)
            }
            let effectivePath = currentTranscript ?? discoveredTranscript?.path
            var parsedEntries: [GlobalAgentTranscriptEntry]?
            var nextTranscriptMeta: (path: String, size: UInt64, mtime: TimeInterval)?
            if (streaming || watchBackgroundTranscript), let path = effectivePath,
               let attrs = try? FileManager.default.attributesOfItem(atPath: path) {
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                if path != prevPath || size != prevSize || mtime != prevMtime {
                    if let raw = try? String(contentsOfFile: path, encoding: .utf8) {
                        parsedEntries = GlobalAgentTranscriptDecoder.parseLines(raw)
                        nextTranscriptMeta = (path, size, mtime)
                    }
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pollInFlight = false
                guard self.sessionGeneration == gen else { return }
                if hookRead.nextByteOffset > self.hookByteOffset {
                    self.hookByteOffset = hookRead.nextByteOffset
                }
                if let discovered = discoveredTranscript, self.transcriptPath == nil {
                    self.conversationID = self.conversationID ?? discovered.cid
                    self.transcriptPath = discovered.path
                }
                for ev in hookRead.events {
                    self.applyHookEvent(ev)
                }
                if let entries = parsedEntries, let meta = nextTranscriptMeta {
                    self.lastTranscriptPath = meta.path
                    self.lastTranscriptSize = meta.size
                    self.lastTranscriptMtime = meta.mtime
                    if self.activeAssistantID != nil {
                        if self.turnStartStepIndex < 0 && !self.sawCurrentTurnHookEvent && self.conversationID != nil {
                            // Discovered an existing resumed conversation's transcript before PreInvocation arrived:
                            // anchor the baseline at its historical tail instead of replaying prior-turn tool steps.
                            let maxStep = GlobalAgentTranscriptDecoder.maxStepIndex(in: entries)
                            self.turnStartStepIndex = max(self.lastSyncedMaxStepIndex, maxStep)
                            self.lastSyncedMaxStepIndex = self.turnStartStepIndex
                        } else {
                            self.applyTranscriptEntries(entries)
                        }
                    } else if watchBackgroundTranscript {
                        self.recoverReactiveTranscriptEntriesIfNeeded(
                            entries,
                            finalizeIfCompleted: true,
                            reason: nil,
                            error: nil
                        )
                    }
                }
            }
        }
    }

    private func refreshLivePTYPreview() {
        guard let id = activeAssistantID, let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        let lines = captureViewportLines()
        guard !lines.isEmpty else { return }

        let now = Date()
        let joined = lines.joined(separator: "\n")
        let isIdleAtPrompt = GlobalAgentPTYStreamExtractor.isIdleAtInputPrompt(viewportLines: lines)
        let hasBusy = GlobalAgentPTYStreamExtractor.hasActiveBusyIndicator(viewportLines: lines)

        let turnVisibleOnPTY = sawCurrentTurnHookEvent || joined != turnBaselineViewport
        if turnVisibleOnPTY && transcriptCompletedSince == nil {
            let snap = GlobalAgentPTYStreamExtractor.extract(viewportLines: lines)
            if let activity = snap.liveActivity, !activity.isEmpty {
                let hasRunningHookTool = messages[idx].toolSteps.contains(where: \.isRunning)
                if !hasRunningHookTool {
                    activeStatusText = activity
                }
            }
            // Wait until agy has started invoking (hook event or live spinner/activity) before
            // scraping PTY prose so freshly echoed prompt/injected context never flashes in the UI.
            if sawCurrentTurnHookEvent || snap.liveActivity != nil {
                let merged = GlobalAgentPTYStreamExtractor.mergeStreamingReply(
                    committed: turnCommittedReplyText,
                    liveProse: snap.liveProse
                )
                if !merged.isEmpty && messages[idx].text != merged {
                    messages[idx].text = merged
                }
            }
        }

        let hasReplyText = !messages[idx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if turnVisibleOnPTY && isIdleAtPrompt && !hasBusy && !invocationInFlight && joined == lastViewportSnapshot {
            if ptyIdleSince == nil { ptyIdleSince = now }
        } else {
            ptyIdleSince = nil
        }
        lastViewportSnapshot = joined

        // Defense-in-depth completion across three independent signals (Transcript+PTY,
        // pure-text PostInvocation+Transcript, and pure-PTY stable idle prompt).
        if GlobalAgentTurnCompletionFallback.shouldFinalize(
            now: now,
            hasReplyText: hasReplyText,
            hasRunningTools: messages[idx].toolSteps.contains(where: \.isRunning),
            invocationInFlight: invocationInFlight,
            transcriptCompletedSince: transcriptCompletedSince,
            pureTextPostInvocationAt: pureTextPostInvocationAt,
            ptyIdleSince: ptyIdleSince,
            isPTYIdleAtPrompt: isIdleAtPrompt,
            hasPTYBusyIndicator: hasBusy
        ) {
            syncTranscriptNow()
            finalizeActiveTurn(reason: nil, error: nil)
        }
    }

    /// Deterministic fallback transcript locator: only matches a transcript modified after `since`
    /// whose `USER_INPUT` contains our exact turn prompt snippet.
    private nonisolated static func discoverTranscriptForCurrentTurn(
        since startedAt: Date,
        matchingSnippet snippet: String
    ) -> (cid: String, path: String)? {
        let brainRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: brainRoot,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let cutoff = startedAt.addingTimeInterval(-3)
        var candidates: [(Date, String, URL)] = []
        for dir in dirs {
            let logURL = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  mtime >= cutoff else { continue }
            candidates.append((mtime, dir.lastPathComponent, logURL))
        }
        candidates.sort { $0.0 > $1.0 }
        for (_, cid, url) in candidates.prefix(5) {
            if let text = try? String(contentsOf: url, encoding: .utf8), text.contains(snippet) {
                return (cid, url.path)
            }
        }
        return nil
    }

    /// Starts a live assistant turn when `agy` wakes up autonomously (e.g. a background
    /// `herdr agent wait` task, subagent, or scheduled timer finishes after a prior foreground turn).
    private func beginReactiveAssistantTurn(initialNumSteps: Int?) {
        guard !isStreaming, activeAssistantID == nil else { return }
        if let initialNumSteps, initialNumSteps > 0 {
            turnStartStepIndex = max(lastSyncedMaxStepIndex, initialNumSteps - 1)
        } else if lastSyncedMaxStepIndex >= 0 {
            turnStartStepIndex = lastSyncedMaxStepIndex
        } else {
            refreshTranscriptBaseline()
        }

        let assistantMsg = GlobalAgentMessage(
            role: .assistant,
            text: "",
            modelLabel: selectedModelOption.shortLabel,
            isStreaming: true
        )
        messages.append(assistantMsg)
        activeAssistantID = assistantMsg.id
        activeTurnIsReactive = true
        turnStartedAt = Date()
        toolStartTimes = [:]
        turnCommittedReplyText = ""
        turnBaselineViewport = captureViewportLines().joined(separator: "\n")
        lastViewportSnapshot = ""
        sawCurrentTurnHookEvent = true
        invocationInFlight = true
        invocationSawToolCall = false
        pureTextPostInvocationAt = nil
        transcriptCompletedSince = nil
        ptyIdleSince = nil
        isStreaming = true
        activeStatusText = "后台任务返回，整理结果…"
    }

    private func recoverReactiveTranscriptIfNeeded(
        finalizeIfCompleted: Bool,
        reason: String?,
        error: String?
    ) {
        guard !isStreaming, activeAssistantID == nil,
              let path = transcriptPath,
              let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path) {
            lastTranscriptPath = path
            lastTranscriptSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            lastTranscriptMtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        }
        let entries = GlobalAgentTranscriptDecoder.parseLines(raw)
        recoverReactiveTranscriptEntriesIfNeeded(
            entries,
            finalizeIfCompleted: finalizeIfCompleted,
            reason: reason,
            error: error
        )
    }

    private func recoverReactiveTranscriptEntriesIfNeeded(
        _ entries: [GlobalAgentTranscriptEntry],
        finalizeIfCompleted: Bool,
        reason: String?,
        error: String?
    ) {
        guard !isStreaming, activeAssistantID == nil else { return }
        let baseline = max(lastSyncedMaxStepIndex, turnStartStepIndex)
        let timeline = GlobalAgentTranscriptDecoder.extractTurnTimeline(from: entries, afterStepIndex: baseline)
        let hasNewReply = !timeline.replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasNewReply else { return }
        beginReactiveAssistantTurn(initialNumSteps: baseline >= 0 ? baseline + 1 : nil)
        applyTranscriptEntries(entries)
        let completedInTranscript = GlobalAgentTranscriptDecoder.isTurnCompletedInTranscript(
            entries: entries,
            afterStepIndex: turnStartStepIndex
        )
        if finalizeIfCompleted && (completedInTranscript || reason != nil || error != nil) {
            if reason == nil {
                hasBackgroundTaskRunning = false
            }
            finalizeActiveTurn(reason: reason, error: error)
        }
    }

    private func advanceSyncedTranscriptWatermark() {
        guard let path = transcriptPath,
              let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let maxStep = GlobalAgentTranscriptDecoder.maxStepIndex(in: GlobalAgentTranscriptDecoder.parseLines(raw))
        if maxStep > lastSyncedMaxStepIndex {
            lastSyncedMaxStepIndex = maxStep
        }
    }

    private func applyHookEvent(_ event: GlobalAgentHookEvent) {
        // Any official hook firing proves the workspace is trusted and the interactive session is live.
        switch event {
        case .ignored:
            return
        default:
            sawCurrentTurnHookEvent = true
            if !ptyReadyForInput {
                trustConfirmed = true
                ptyReadyForInput = true
                ptyPreTrustBuffer = ""
                interactiveGatePrompt = nil
            }
        }

        switch event {
        case .sessionStart(let cid, let path, _):
            conversationID = cid
            if let path { transcriptPath = path }
            if isStreaming { activeStatusText = "思考中…" }

        case .preInvocation(let cid, let path, _, let initialNumSteps):
            if let cid { conversationID = cid }
            if let path { transcriptPath = path }
            if !isStreaming && activeAssistantID == nil {
                beginReactiveAssistantTurn(initialNumSteps: initialNumSteps)
            } else if let initialNumSteps, initialNumSteps > 0 {
                // Anchor baseline on resumed `--conversation` turns and drop any stale pre-baseline tool steps.
                if turnStartStepIndex < 0 {
                    turnStartStepIndex = max(lastSyncedMaxStepIndex, initialNumSteps - 1)
                    if let id = activeAssistantID, let idx = messages.firstIndex(where: { $0.id == id }) {
                        messages[idx].toolSteps.removeAll { $0.stepIndex <= turnStartStepIndex }
                    }
                }
            }
            invocationInFlight = true
            invocationSawToolCall = false
            pureTextPostInvocationAt = nil
            transcriptCompletedSince = nil
            ptyIdleSince = nil
            if isStreaming {
                activeStatusText = activeTurnIsReactive ? "后台任务返回，整理结果…" : "思考中…"
            }

        case .postInvocation(let cid, let path, _):
            if let cid { conversationID = cid }
            if let path { transcriptPath = path }
            invocationInFlight = false
            if !isStreaming && activeAssistantID == nil {
                recoverReactiveTranscriptIfNeeded(finalizeIfCompleted: false, reason: nil, error: nil)
                return
            }
            if !invocationSawToolCall {
                pureTextPostInvocationAt = Date()
            }
            syncTranscriptNow()

        case .preToolUse(let stepIdx, let name, let summary, let cid, let path):
            if let cid { conversationID = cid }
            if let path { transcriptPath = path }
            if !isStreaming && activeAssistantID == nil {
                beginReactiveAssistantTurn(initialNumSteps: nil)
            }
            invocationSawToolCall = true
            pureTextPostInvocationAt = nil
            transcriptCompletedSince = nil
            ptyIdleSince = nil
            guard let id = activeAssistantID, let idx = messages.firstIndex(where: { $0.id == id }) else { return }
            let stepID = "hook-\(stepIdx)-\(name)"
            toolStartTimes[stepIdx] = Date()
            if let existing = messages[idx].toolSteps.firstIndex(where: { $0.id == stepID }) {
                messages[idx].toolSteps[existing].state = "ACTIVE"
                if let summary { messages[idx].toolSteps[existing].summary = summary }
            } else {
                messages[idx].toolSteps.append(
                    GlobalAgentToolStep(
                        id: stepID,
                        stepIndex: stepIdx,
                        name: name,
                        state: "ACTIVE",
                        summary: summary
                    )
                )
            }
            activeStatusText = summary.map { "执行：\($0)" } ?? "调用 \(name)…"

        case .postToolUse(let stepIdx, let name, let error, let cid, let path):
            if let cid { conversationID = cid }
            if let path { transcriptPath = path }
            ptyIdleSince = nil
            guard let id = activeAssistantID, let idx = messages.firstIndex(where: { $0.id == id }) else { return }
            let stepID = "hook-\(stepIdx)-\(name)"
            let elapsed = toolStartTimes[stepIdx].map { Date().timeIntervalSince($0) }
            if let existing = messages[idx].toolSteps.firstIndex(where: { $0.id == stepID }) {
                messages[idx].toolSteps[existing].state = "DONE"
                messages[idx].toolSteps[existing].error = error
                messages[idx].toolSteps[existing].durationSeconds = elapsed
            } else {
                messages[idx].toolSteps.append(
                    GlobalAgentToolStep(
                        id: stepID,
                        stepIndex: stepIdx,
                        name: name,
                        state: "DONE",
                        error: error,
                        durationSeconds: elapsed
                    )
                )
            }
            activeStatusText = "整理结果…"
            syncTranscriptNow()

        case .stop(let cid, let path, let reason, let error, let fullyIdle, let continuationActive):
            if let cid { conversationID = cid }
            if let path { transcriptPath = path }
            invocationInFlight = false
            let terminal = GlobalAgentHookParser.isForegroundTerminalStop(
                fullyIdle: fullyIdle,
                continuationActive: continuationActive,
                terminationReason: reason
            )
            if terminal {
                hasBackgroundTaskRunning = !fullyIdle
            }
            if !isStreaming && activeAssistantID == nil {
                if terminal {
                    recoverReactiveTranscriptIfNeeded(finalizeIfCompleted: true, reason: reason, error: error)
                }
                return
            }
            syncTranscriptNow()
            guard terminal else { return }
            finalizeActiveTurn(reason: reason, error: error)

        case .ignored:
            break
        }
    }

    private func finalizeActiveTurn(reason: String?, error: String?) {
        let wasReactive = activeTurnIsReactive
        var completedReactiveMessage: GlobalAgentMessage?
        if let id = activeAssistantID, let idx = messages.firstIndex(where: { $0.id == id }) {
            if !turnCommittedReplyText.isEmpty {
                messages[idx].text = turnCommittedReplyText
            }
            messages[idx].isStreaming = false
            if let started = turnStartedAt {
                messages[idx].durationSeconds = Date().timeIntervalSince(started)
            }
            for stepIdx in messages[idx].toolSteps.indices where messages[idx].toolSteps[stepIdx].isRunning {
                messages[idx].toolSteps[stepIdx].state = "DONE"
            }
            if let error, !error.isEmpty {
                if messages[idx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    messages[idx].text = error
                    messages[idx].isError = true
                }
                lastError = error
            } else if reason?.lowercased() == "error", messages[idx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                messages[idx].text = "Agy 本轮执行出错，可切到「终端」查看详情。"
                messages[idx].isError = true
            }

            let trimmedReply = messages[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if wasReactive && trimmedReply.isEmpty && messages[idx].toolSteps.isEmpty && !messages[idx].isError {
                // Drop empty/no-op reactive placeholders so spurious hook bursts never leave blank bubbles.
                messages.remove(at: idx)
            } else if wasReactive && !trimmedReply.isEmpty {
                completedReactiveMessage = messages[idx]
            }
        }
        advanceSyncedTranscriptWatermark()
        invocationInFlight = false
        invocationSawToolCall = false
        pureTextPostInvocationAt = nil
        transcriptCompletedSince = nil
        ptyIdleSince = nil
        isStreaming = false
        activeTurnIsReactive = false
        activeStatusText = nil
        activeAssistantID = nil
        if let completedReactiveMessage {
            hasUnreadReply = true
            onBackgroundReplyCompleted?(completedReactiveMessage)
        }
        saveHistory()

        if !queueState.isPaused && !queueState.items.isEmpty {
            if !enableSubprocess {
                dequeueAndDispatchNextIfReady()
            } else {
                let gen = sessionGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.sessionGeneration == gen else { return }
                    self.dequeueAndDispatchNextIfReady()
                }
            }
        }
    }

    private func refreshTranscriptBaseline() {
        guard let path = transcriptPath,
              let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            turnStartStepIndex = max(lastSyncedMaxStepIndex, -1)
            return
        }
        let entries = GlobalAgentTranscriptDecoder.parseLines(raw)
        let maxStep = GlobalAgentTranscriptDecoder.maxStepIndex(in: entries)
        turnStartStepIndex = max(lastSyncedMaxStepIndex, maxStep)
        if maxStep > lastSyncedMaxStepIndex {
            lastSyncedMaxStepIndex = maxStep
        }
    }

    private func syncTranscriptNow() {
        guard let path = transcriptPath,
              let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path) {
            lastTranscriptPath = path
            lastTranscriptSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            lastTranscriptMtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        }
        applyTranscriptEntries(GlobalAgentTranscriptDecoder.parseLines(raw))
    }

    private func applyTranscriptEntries(_ entries: [GlobalAgentTranscriptEntry]) {
        let maxStep = GlobalAgentTranscriptDecoder.maxStepIndex(in: entries)
        if maxStep > lastSyncedMaxStepIndex {
            lastSyncedMaxStepIndex = maxStep
        }
        guard let id = activeAssistantID, let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        let timeline = GlobalAgentTranscriptDecoder.extractTurnTimeline(from: entries, afterStepIndex: turnStartStepIndex)
        if !timeline.replyText.isEmpty {
            turnCommittedReplyText = timeline.replyText
            if messages[idx].text != timeline.replyText {
                messages[idx].text = timeline.replyText
            }
        }
        let isCompleted = GlobalAgentTranscriptDecoder.isTurnCompletedInTranscript(entries: entries, afterStepIndex: turnStartStepIndex)
        if isCompleted {
            if transcriptCompletedSince == nil {
                transcriptCompletedSince = Date()
            }
        } else {
            transcriptCompletedSince = nil
        }
        var merged = messages[idx].toolSteps.filter { $0.stepIndex > turnStartStepIndex }
        if !timeline.toolSteps.isEmpty {
            // Merge transcript tool outputs into hook-tracked tool steps, or append when hooks haven't fired.
            var matchedHookIndices = Set<Int>()
            for trStep in timeline.toolSteps {
                if let exactIdx = merged.firstIndex(where: { $0.id == trStep.id }) {
                    merged[exactIdx].state = trStep.state
                    if let out = trStep.outputPreview { merged[exactIdx].outputPreview = out }
                    if let err = trStep.error { merged[exactIdx].error = err }
                    if merged[exactIdx].summary == nil, let sum = trStep.summary { merged[exactIdx].summary = sum }
                    matchedHookIndices.insert(exactIdx)
                } else if let hookIdx = merged.enumerated().first(where: { (i, existing) in
                    !matchedHookIndices.contains(i)
                        && existing.id.hasPrefix("hook-")
                        && (existing.stepIndex == trStep.stepIndex || existing.name == trStep.name)
                })?.offset {
                    matchedHookIndices.insert(hookIdx)
                    if let out = trStep.outputPreview { merged[hookIdx].outputPreview = out }
                    if let err = trStep.error, merged[hookIdx].error == nil { merged[hookIdx].error = err }
                    if merged[hookIdx].summary == nil, let sum = trStep.summary { merged[hookIdx].summary = sum }
                    if !trStep.isRunning { merged[hookIdx].state = "DONE" }
                } else {
                    merged.append(trStep)
                }
            }
        }
        // Once transcript.jsonl commits a terminal PLANNER_RESPONSE (DONE, no tool_calls),
        // any lingering ACTIVE hook step from an earlier invocation had a dropped/unmatched
        // PostToolUse and must not deadlock turn completion.
        if isCompleted {
            for stepIdx in merged.indices where merged[stepIdx].isRunning {
                merged[stepIdx].state = "DONE"
            }
        }
        if merged != messages[idx].toolSteps {
            messages[idx].toolSteps = merged
        }
    }

    private func failActiveTurn(_ message: String) {
        if let id = activeAssistantID, let idx = messages.firstIndex(where: { $0.id == id }) {
            messages[idx].isStreaming = false
            if messages[idx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                messages[idx].text = message
                messages[idx].isError = true
            }
        }
        lastError = message
        invocationInFlight = false
        invocationSawToolCall = false
        pureTextPostInvocationAt = nil
        transcriptCompletedSince = nil
        ptyIdleSince = nil
        isStreaming = false
        hasBackgroundTaskRunning = false
        activeTurnIsReactive = false
        activeStatusText = nil
        activeAssistantID = nil
        pendingPrompt = nil
        saveHistory()
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        terminalRunning = false
        ptyReadyForInput = false
        hasBackgroundTaskRunning = false
        activeTurnIsReactive = false
        pollTimer?.invalidate()
        pollTimer = nil
        if isStreaming {
            syncTranscriptNow()
            failActiveTurn("交互式 Agy 会话已结束（退出码 \(exitCode ?? -1)），再次发送将自动重连。")
        }
    }

    // MARK: - Persistence & Model Discovery

    private func loadHistory() {
        guard let historyURL, let data = try? Data(contentsOf: historyURL),
              let saved = try? JSONDecoder().decode(PersistedGlobalAgentHistory.self, from: data) else {
            return
        }
        conversationID = saved.conversationID
        if let cid = saved.conversationID,
           let resolved = Self.resolveTranscriptPath(forConversationID: cid) {
            transcriptPath = resolved
            advanceSyncedTranscriptWatermark()
        }
        messages = saved.messages.suffix(40).map { msg in
            var copy = msg
            copy.isStreaming = false
            return copy
        }
    }

    static func resolveTranscriptPath(
        forConversationID cid: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        let trimmed = cid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("..") else { return nil }
        let path = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".gemini/antigravity-cli/brain/\(trimmed)/.system_generated/logs/transcript.jsonl")
            .path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    private func saveHistory() {
        guard enableSubprocess, let historyURL else { return }
        let snapshot = PersistedGlobalAgentHistory(
            conversationID: conversationID,
            modelSlug: selectedModel,
            messages: Array(messages.suffix(40))
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        ioQueue.async {
            let dir = historyURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmp = dir.appendingPathComponent(".global-agent-history.\(ProcessInfo.processInfo.processIdentifier).tmp")
            if (try? data.write(to: tmp, options: .atomic)) != nil {
                _ = try? FileManager.default.replaceItemAt(historyURL, withItemAt: tmp)
            }
        }
    }

    private func stripANSI(_ input: String) -> String {
        guard input.contains("\u{1B}") else { return input }
        let pattern = #"\x1B\[[0-9;?]*[ -/]*[@-~]|\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#
        return input.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    }

    nonisolated private static func fetchModels(agyPath: String, environment: [String: String]) -> [GlobalAgentModelOption] {
        let proc = Process()
        let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: agyPath)
        proc.arguments = ["models"]
        proc.environment = environment
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return [] }
        let timeout = DispatchWorkItem { if proc.isRunning { proc.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return [] }
        return GlobalAgentModelOption.parseModelsOutput(text)
    }
}
