import AppKit
import Combine
import Foundation
import SwiftUI
import UserNotifications

@MainActor
final class ControlCenterModel: ObservableObject, @preconcurrency TermbridgeClientListener {
    enum LoadState: Equatable {
        case loading
        case ready
        case error(String)
    }

    enum RemovalRisk: Equatable {
        case safe
        case lastConnection
        case lastReachableConnection
        case lastManualConnection
    }

    enum RemovalError: LocalizedError, Equatable {
        case lastUsableConnection(RemovalRisk)

        var errorDescription: String? {
            switch self {
            case .lastUsableConnection(.lastConnection):
                return "这是当前唯一的远端连接源，删除后将无法连接远端电脑（需重新配对）。"
            case .lastUsableConnection(.lastReachableConnection):
                return "这是当前唯一在线可用的连接，其余连接尚未就绪。删除后可能立即失去远端连接。"
            case .lastUsableConnection(.lastManualConnection):
                return "这是当前唯一的手动配对连接，其余条目均为自动发现连接。"
            case .lastUsableConnection(.safe):
                return nil
            }
        }
    }

    @Published private(set) var agents: [AgentRecord] = []
    @Published private(set) var projects: [ProjectRecord] = []
    @Published private(set) var availableProjectDirectories: [String] = []
    @Published private(set) var availableProjectWorkspaces: [String] = []
    @Published var projectMutationError: String?
    @Published private(set) var quotaState = MacQuotaState()
    @Published private(set) var generatedAt: Date?
    @Published private(set) var state: LoadState = .loading
    @Published private(set) var phoneHubStatus = "Checking Phone / Watch Hub"
    @Published private(set) var phoneHubOnline = false
    @Published private(set) var topology: RelayTopology?
    @Published private(set) var canClearHostIDAndRediscover = false
    @Published private(set) var localOnlyRelayNotice = false
    @Published private(set) var reachableProfileIDs: Set<UUID> = []

    @Published private(set) var profiles: [ConnectionSettings] = []
    @Published private(set) var activeProfileID: UUID?
    @Published private(set) var settingsError: String?
    @Published private(set) var sessionCreator: MacSessionCreation?
    @Published private(set) var sessionCreationError: String?
    @Published private(set) var loadingConnections = false
    private var connectionLoad: Task<Void, Never>?
    private let connectionStore: MacConnectionStore
    private let cliSettingsURL: URL?
    private let localHostIDProvider: @MainActor () -> String?
    private var remote: TermbridgeClient?
    private var retryAt = Date.distantPast
    private var remoteConsecutiveFailures = 0
    private var remoteReady = false
    var activeProfile: ConnectionSettings? { profiles.first { $0.id == activeProfileID } }
    var sourceName: String { activeProfile?.displayName ?? "本机" }
    var localHostID: String? {
        if let value = localHostIDProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
        if servicesEnabled,
           let lanID = MacLANServices.shared.sharing.localHostID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !lanID.isEmpty
        {
            return lanID
        }
        return nil
    }

    private let servicesEnabled: Bool
    private var timer: Timer?
    let notifications: MacNotificationCoordinator
    let peer: MacPeerService
    let fleetEvents = FleetEventStore()
    @Published var notificationError: String?
    let popoverModeState = ControlCenterModeState()
    var popoverMode: ControlCenterMode {
        get { popoverModeState.mode }
        set {
            if popoverModeState.mode != newValue {
                popoverModeState.mode = newValue
            }
        }
    }
    var openSwiftUIWindow: ((String) -> Void)?
    private var fallbackWindows: [String: NSWindow] = [:]
    private var monitors: [UUID: MacHostMonitor] = [:]
    private var transitions = MacNotificationTransitions()
    private var lastPhoneProbeAt = Date.distantPast
    private lazy var localHostIDCache: String? = try? TerminalLaunch.localHostId()
    private let contextURL: URL
    private let localProjectStore: MacLocalProjectStore
    private let localQuotaStore: MacQuotaStore
    private let loadLocalAgents: (@Sendable () throws -> [AgentRecord])?
    private let contextSnapshotCache = ContextSnapshotCache()
    private var localRefresh: Task<Void, Never>?
    private var liveLocalAgents: [AgentRecord] = []
    private var liveLocalProjects: [ProjectRecord] = []
    private var localSearchContents: [String: String] = [:]
    private var localHerdrSearchContents: [String: String] = [:]
    private var remoteSearchContents: [UUID: [String: String]] = [:]
    private var quickSearchCorpusTask: Task<Void, Never>?
    private var pendingQuickSearchCorpusRequestID: String?
    private var terminals: [String: TerminalWindowController] = [:]
    /// The single window of the navigator mode, created on first use.
    private var navigator: SessionNavigatorController?
    private var desktops: [UUID: MacRemoteDesktopWindow] = [:]
    private var openingSessions: Set<String> = []
    private var terminationObserver: AnyCancellable?
    private var quickSearchPanel: SessionQuickSearchPanelController?
    private var quickSearchKeyMonitor: Any?
    let globalAgentDraft = GlobalAgentDraftState()
    private(set) lazy var globalAgent: GlobalAgentRuntime = {
        let rt = GlobalAgentRuntime(enableSubprocess: servicesEnabled)
        rt.contextProvider = { [weak self] in
            self?.makeGlobalAgentTurnContext() ?? GlobalAgentTurnContext(agents: [], sourceName: "本机")
        }
        return rt
    }()
    private var globalAgentPanel: GlobalAgentPanelController?
    private var globalHotKey: GlobalHotKey?

    init(contextURL: URL = ProcessInfo.processInfo.environment["TB_CONTEXT_STATE"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".termbridge/context.json"),
         projectsURL: URL? = nil,
         quotaStore: MacQuotaStore? = nil,
         profiles initialProfiles: [ConnectionSettings]? = nil, startServices: Bool = true,
         connectionStore: MacConnectionStore = MacConnectionStore(), cliSettingsURL: URL? = nil, notifications: MacNotificationCoordinator? = nil,
         loadConnections: (@Sendable () throws -> [ConnectionSettings])? = nil,
         loadLocalAgents: (@Sendable () throws -> [AgentRecord])? = nil,
         localHostIDProvider: (@MainActor () -> String?)? = nil) {
        self.notifications = notifications ?? .shared
        self.peer = MacPeerService(file: startServices ? MacPeerService.defaultFile : nil)
        self.contextURL = contextURL
        self.localProjectStore = projectsURL.map { MacLocalProjectStore(fileURL: $0) } ?? MacLocalProjectStore()
        self.localQuotaStore = quotaStore ?? MacQuotaStore(recordHistory: startServices)
        self.localHostIDProvider = localHostIDProvider ?? { try? TerminalLaunch.localHostId() }
        if let loadLocalAgents { self.loadLocalAgents = loadLocalAgents }
        else if startServices { self.loadLocalAgents = { @Sendable in try HerdrTerminalIdentity.currentAgents() } }
        else { self.loadLocalAgents = nil }
        self.servicesEnabled = startServices
        self.connectionStore = connectionStore
        self.cliSettingsURL = cliSettingsURL
        terminationObserver = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.disconnectTerminals() }
        if let initialProfiles {
            profiles = MacConnectionCatalog.sanitizing(
                ConnectionProfileState(profiles: initialProfiles, activeID: nil),
                localHostID: localHostID
            ).profiles
        }
        else {
            loadingConnections = true
            let fallback = cliConnection()
            // Keychain may wait for an unlock/consent dialog. It must never hold
            // the UI thread or prevent this App's independent LAN server starting.
            let load = Task.detached(priority: .userInitiated) {
                var saved = try loadConnections?() ?? connectionStore.load()
                try Task.checkCancellation()
                if saved.isEmpty, let fallback {
                    try connectionStore.save([fallback]); saved = [fallback]
                }
                return saved
            }
            connectionLoad = Task { [weak self] in
                let result = await withTaskCancellationHandler(operation: { await load.result }, onCancel: { load.cancel() })
                guard !Task.isCancelled, let self else { return }
                self.loadingConnections = false
                switch result {
                case .success(let saved):
                    let savedActive = UserDefaults.standard.string(forKey: "activeMacConnection").flatMap(UUID.init(uuidString:))
                    let sanitized = MacConnectionCatalog.sanitizing(
                        ConnectionProfileState(profiles: saved, activeID: savedActive),
                        localHostID: self.localHostID)
                    self.profiles = sanitized.profiles
                    self.activeProfileID = sanitized.activeID
                    if sanitized.profiles != saved {
                        try? self.connectionStore.save(sanitized.profiles)
                    }
                case .failure(let error): self.settingsError = error.localizedDescription
                }
                self.refresh()
            }
        }
        self.notifications.bind(open: { [weak self] in self?.openNotification($0) },
                                error: { [weak self] in self?.showNotificationError($0) })
        refresh()
        guard startServices else { return }
        MacLANAutomation.shared.model = self
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        self.notifications.refreshPermission(requestIfNeeded: notificationsEnabled)
        fleetEvents.startTicking()
        reloadGlobalHotKey()
        installQuickSearchShortcutMonitor()
    }

    deinit {
        timer?.invalidate(); connectionLoad?.cancel(); localRefresh?.cancel()
        if let quickSearchKeyMonitor { NSEvent.removeMonitor(quickSearchKeyMonitor) }
    }

    private func installQuickSearchShortcutMonitor() {
        guard quickSearchKeyMonitor == nil else { return }
        quickSearchKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard flags == [.command, .shift],
                  event.charactersIgnoringModifiers?.lowercased() == "p" else {
                return event
            }
            Task { @MainActor [weak self] in self?.toggleQuickSearch() }
            return nil
        }
    }

    func toggleQuickSearch() {
        ensureQuickSearchPanel().toggle()
    }

    func showQuickSearch() {
        ensureQuickSearchPanel().present()
    }

    private func ensureQuickSearchPanel() -> SessionQuickSearchPanelController {
        if let quickSearchPanel { return quickSearchPanel }
        let created = SessionQuickSearchPanelController(model: self)
        quickSearchPanel = created
        return created
    }

    func quickSearchCorpus() -> (agents: [AgentRecord], herdrContents: [String: String], hostTitle: String) {
        var contents: [String: String]
        if let activeProfileID {
            contents = remoteSearchContents[activeProfileID] ?? [:]
        } else {
            contents = localSearchContents
            for (sessionId, text) in localHerdrSearchContents where !text.isEmpty {
                if let existing = contents[sessionId], !existing.isEmpty {
                    contents[sessionId] = existing + "\n" + text
                } else {
                    contents[sessionId] = text
                }
            }
        }
        // Supplement with live terminal buffer text from currently connected sessions
        // (covers both local sessions and remote Host sessions already open in this app).
        let openSessions: [TerminalSessionController] = (navigator?.liveSessions ?? []) + terminals.values.map(\.session)
        for session in openSessions where session.connection?.id == activeProfileID {
            let raw = String(decoding: session.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let tail = trimmed.count > 16_000 ? String(trimmed.suffix(16_000)) : trimmed
            if let existing = contents[session.agent.sessionId], !existing.isEmpty {
                contents[session.agent.sessionId] = existing + "\n" + tail
            } else {
                contents[session.agent.sessionId] = tail
            }
        }
        return (agents: agents, herdrContents: contents, hostTitle: sourceName)
    }

    /// Asynchronously fetches full recent Herdr/PTY scrollback for Cmd+Shift+P so both
    /// local panes and remote Host sessions search deep terminal output beyond the 1-line preview.
    func refreshQuickSearchCorpusAsync() {
        quickSearchCorpusTask?.cancel()
        quickSearchCorpusTask = nil
        pendingQuickSearchCorpusRequestID = nil

        if let profileID = activeProfileID {
            guard let remote, remoteReady else {
                quickSearchPanel?.setCorpusSyncing(false)
                return
            }
            let requestID = UUID().uuidString.lowercased()
            pendingQuickSearchCorpusRequestID = requestID
            quickSearchPanel?.setCorpusSyncing(true)
            let sent = remote.sendControl([
                "t": .string("session_search_corpus"),
                "requestId": .string(requestID),
            ])
            if !sent {
                pendingQuickSearchCorpusRequestID = nil
                quickSearchPanel?.setCorpusSyncing(false)
                return
            }
            quickSearchCorpusTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard let self, !Task.isCancelled,
                      self.pendingQuickSearchCorpusRequestID == requestID,
                      self.activeProfileID == profileID else { return }
                self.pendingQuickSearchCorpusRequestID = nil
                self.quickSearchPanel?.setCorpusSyncing(false)
            }
            return
        }

        let paneIds = agents.compactMap { agent -> String? in
            guard agent.source == "herdr" else { return nil }
            if let paneId = agent.paneId, !paneId.isEmpty { return paneId }
            if agent.sessionId.hasPrefix("herdr:") {
                return String(agent.sessionId.dropFirst("herdr:".count))
            }
            return nil
        }
        guard !paneIds.isEmpty else {
            quickSearchPanel?.setCorpusSyncing(false)
            return
        }
        quickSearchPanel?.setCorpusSyncing(true)
        quickSearchCorpusTask = Task { [weak self] in
            let fetched = await Task.detached(priority: .userInitiated) {
                HerdrTerminalIdentity.recentPaneContents(paneIds: paneIds, lines: 300, maxChars: 12_000)
            }.value
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                self.quickSearchCorpusTask = nil
                guard self.activeProfileID == nil else {
                    self.quickSearchPanel?.setCorpusSyncing(false)
                    return
                }
                if !fetched.isEmpty {
                    self.localHerdrSearchContents = fetched
                }
                self.quickSearchPanel?.setCorpusSyncing(false)
                let updated = self.quickSearchCorpus()
                self.quickSearchPanel?.applyUpdatedCorpus(
                    agents: updated.agents,
                    herdrContents: updated.herdrContents,
                    hostTitle: updated.hostTitle
                )
            }
        }
    }

    func openFromQuickSearch(_ agent: AgentRecord) {
        open(agent)
    }

    func toggleGlobalAgent() {
        ensureGlobalAgentPanel().toggle()
    }

    func showGlobalAgent() {
        ensureGlobalAgentPanel().show()
    }

    func popOutGlobalAgentToFloatingPanel(tab: GlobalAgentHUDTab = .chat) {
        ensureGlobalAgentPanel().show(tab: tab, expand: true)
    }

    /// Opens a top-level App window reliably from both SwiftUI Scenes and AppKit's native NSPopover / NSMenu.
    func openAppWindow(_ id: String) {
        if let openSwiftUIWindow {
            openSwiftUIWindow(id)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if let existing = fallbackWindows[id] {
            if id == "new-session" {
                existing.contentViewController = makeFallbackWindowController(for: id)
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard let controller = makeFallbackWindowController(for: id) else { return }
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        switch id {
        case "connection-settings":
            window.title = "设置"
            window.setContentSize(NSSize(width: 920, height: 680))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        case "new-session":
            window.title = "新建对话"
            window.styleMask = [.titled, .closable]
        default:
            window.title = "TermBridge"
            window.setContentSize(NSSize(width: 410, height: 560))
            window.styleMask = [.titled, .closable, .miniaturizable]
        }
        window.center()
        fallbackWindows[id] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeFallbackWindowController(for id: String) -> NSViewController? {
        switch id {
        case "connection-settings":
            return NSHostingController(rootView: ConnectionSettingsView(model: self))
        case "new-session":
            if let creator = sessionCreator {
                return NSHostingController(rootView: NewSessionView(creator: creator).id(ObjectIdentifier(creator)))
            }
            let message = sessionCreationError ?? "请先从会话列表选择一个 Host。"
            return NSHostingController(rootView: Text(message).padding(24).frame(width: 440))
        case "sessions":
            return NSHostingController(rootView: ControlCenterView(model: self))
        default:
            return nil
        }
    }

    @discardableResult
    func sendGlobalAgentDraft() -> Bool {
        let text = globalAgentDraft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = globalAgentDraft.attachments
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return false }
        let accepted = globalAgent.submitOrEnqueue(text, attachments: pendingAttachments, context: makeGlobalAgentTurnContext())
        guard accepted else { return false }
        globalAgentDraft.text = ""
        globalAgentDraft.attachments = []
        globalAgentDraft.attachmentError = nil
        return true
    }

    @discardableResult
    func steerGlobalAgentDraft() -> Bool {
        let text = globalAgentDraft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = globalAgentDraft.attachments
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return false }
        let accepted = globalAgent.steerNow(text, attachments: pendingAttachments, context: makeGlobalAgentTurnContext())
        guard accepted else { return false }
        globalAgentDraft.text = ""
        globalAgentDraft.attachments = []
        globalAgentDraft.attachmentError = nil
        return true
    }

    func editQueuedGlobalAgentItem(_ id: UUID) {
        guard let item = globalAgent.removeQueuedItem(id: id) else { return }
        let existing = globalAgentDraft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if existing.isEmpty {
            globalAgentDraft.text = item.text
        } else if !item.text.isEmpty {
            globalAgentDraft.text = item.text + "\n" + existing
        }
        if !item.attachments.isEmpty {
            globalAgentDraft.attachments.insert(contentsOf: item.attachments, at: 0)
        }
        globalAgentDraft.focusNonce &+= 1
    }

    func steerQueuedGlobalAgentItem(_ id: UUID) {
        globalAgent.steerQueuedItem(id: id, context: makeGlobalAgentTurnContext())
    }

    @discardableResult
    func submitGlobalAgentPrompt(_ prompt: String, attachments: [GlobalAgentAttachment] = []) -> Bool {
        globalAgent.submitOrEnqueue(prompt, attachments: attachments, context: makeGlobalAgentTurnContext())
    }

    func reloadGlobalHotKey() {
        guard servicesEnabled else { return }
        if globalHotKey == nil { globalHotKey = GlobalHotKey() }
        globalHotKey?.register(preset: GlobalHotKeyPreset.current) { [weak self] in
            self?.toggleGlobalAgent()
        }
    }

    private func ensureGlobalAgentPanel() -> GlobalAgentPanelController {
        if let globalAgentPanel { return globalAgentPanel }
        let controller = GlobalAgentPanelController(model: self, runtime: globalAgent, draftState: globalAgentDraft)
        self.globalAgentPanel = controller
        return controller
    }

    func makeGlobalAgentTurnContext() -> GlobalAgentTurnContext {
        let eventsInfo = fleetEvents.recentEventsDigest(limit: 6)
        let otherHosts = fleetEvents.otherHostsFleetDigest(excludingActiveProfileID: activeProfileID)
        return GlobalAgentTurnContext(
            agents: agents,
            sourceName: sourceName,
            isRemoteHost: activeProfile != nil,
            remoteHostID: activeProfile?.hostID,
            otherHostsDigest: otherHosts.isEmpty ? nil : otherHosts,
            recentEventsDigest: eventsInfo.digest.isEmpty ? nil : eventsInfo.digest,
            recentEventsFingerprint: eventsInfo.fingerprint.isEmpty ? nil : eventsInfo.fingerprint,
            recentEventsJSONData: fleetEvents.recentEventsJSONData(limit: 20)
        )
    }

    var attentionCount: Int { agents.count(where: \.needsAttention) }
    var workingCount: Int { agents.count(where: \.isWorking) }
    var menuTitle: String {
        let total = max(attentionCount, fleetEvents.actionableCount)
        return total > 0 ? "TB \(total)" : "TB"
    }

    func refresh() {
        if servicesEnabled { peer.refresh(profiles: profiles) }
        refreshNotificationMonitoring()
        if let loadLocalAgents { refreshLocalAgents(using: loadLocalAgents) }
        if let profile = activeProfile {
            if let remote, remoteReady {
                remote.sendControl(["t": .string("session_list")])
                remote.sendControl(["t": .string("projects_list")])
            }
            else if remote == nil && Date() >= retryAt { connect(profile) }
            return
        }
        if loadLocalAgents == nil { do {
            let loaded = try contextSnapshotCache.loadRequired(from: contextURL)
            let snapshot = loaded.snapshot
            localSearchContents = loaded.searchContents
            let nextAgents = AgentRecord.prioritized(snapshot.records)
            agents = nextAgents
            let nextProjects = localProjectStore.loadIfChanged(agents: nextAgents)
            liveLocalProjects = nextProjects
            projects = nextProjects
            if servicesEnabled {
                let nextQuota = localQuotaStore.refresh()
                if quotaState != nextQuota { quotaState = nextQuota }
            }
            generatedAt = Date(timeIntervalSince1970: snapshot.generatedAt / 1_000)
            state = .ready
        } catch {
            agents = []
            projects = []
            localSearchContents = [:]
            generatedAt = nil
            state = .error("Host context is unavailable")
        } }
        if servicesEnabled && Date().timeIntervalSince(lastPhoneProbeAt) >= 15 {
            lastPhoneProbeAt = Date()
            probePhoneHub()
        }
    }

    func refreshQuotaNow() {
        let store = localQuotaStore
        Task { [weak self] in
            let next = await Task.detached(priority: .userInitiated) {
                store.refresh(force: true)
            }.value
            guard let self else { return }
            if self.quotaState != next { self.quotaState = next }
        }
    }

    private func refreshLocalAgents(using loader: @escaping @Sendable () throws -> [AgentRecord]) {
        guard localRefresh == nil else { return }
        let contextURL = contextURL
        let cache = contextSnapshotCache
        let projectStore = localProjectStore
        let quotaStore = localQuotaStore
        let shouldPollQuota = servicesEnabled
        localRefresh = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let (result, loaded, nextQuota) = await Task.detached(priority: .utility) { () -> (Result<[AgentRecord], Error>, ContextSnapshotCache.Loaded?, MacQuotaState?) in
                // Keep Herdr snapshot, multi-MB context.json parsing, and quota tail reads off @MainActor.
                let q = shouldPollQuota ? quotaStore.refresh() : nil
                return (Result { try loader() }, cache.loadIfChanged(from: contextURL), q)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.localRefresh = nil
            if let nextQuota, self.quotaState != nextQuota {
                self.quotaState = nextQuota
            }
            let snapshot = loaded?.snapshot
            // Only recent Host-owned PTYs may supplement the live Herdr list.
            // Cached Herdr rows can never make a missing pane selectable, but fresh Host
            // context metadata (preview, cwd, statusChangedAt, OSC progress/title) enriches
            // panes confirmed present in the live Herdr snapshot.
            // Host refreshes context.json on every status change and at least every 60s
            // heartbeat while alive; allow 180s headroom so steady-state working panes
            // never lose previews or protocol-promoted statuses between heartbeats.
            let age = snapshot.map { Date().timeIntervalSince1970 - $0.generatedAt / 1000 } ?? .infinity
            let isFreshContext = age >= -5 && age <= 180
            if let loaded {
                self.localSearchContents = loaded.searchContents
            }
            let ptys = isFreshContext ? snapshot?.records.filter { $0.source != "herdr" && $0.present } ?? [] : []
            let cachedHerdrByID: [String: AgentRecord] = isFreshContext
                ? Dictionary((snapshot?.records.filter { $0.source == "herdr" } ?? []).map { ($0.sessionId, $0) },
                             uniquingKeysWith: { _, latest in latest })
                : [:]
            switch result {
            case .success(let live):
                let enrichedLive = live.map { record in
                    cachedHerdrByID[record.sessionId].map { record.enriched(with: $0) } ?? record
                }
                self.liveLocalAgents = AgentRecord.prioritized(enrichedLive + ptys)
                let nextLocalProjects = projectStore.loadIfChanged(agents: self.liveLocalAgents)
                self.liveLocalProjects = nextLocalProjects
                if self.activeProfileID == nil {
                    self.agents = self.liveLocalAgents
                    if self.projects != nextLocalProjects { self.projects = nextLocalProjects }
                    self.generatedAt = Date(); self.state = .ready
                }
                self.fleetEvents.ingestSnapshot(
                    hostKey: "local",
                    hostName: "本机",
                    profile: nil,
                    hostID: self.localHostIDCache,
                    isLocal: true,
                    records: self.liveLocalAgents,
                    localHostID: self.localHostIDCache
                )
                if self.servicesEnabled && self.notificationsEnabled { self.publishTransitions(self.liveLocalAgents, profile: nil) }
            case .failure(let error):
                self.liveLocalAgents = AgentRecord.prioritized(ptys)
                let nextLocalProjects = projectStore.loadIfChanged(agents: self.liveLocalAgents)
                self.liveLocalProjects = nextLocalProjects
                if self.activeProfileID == nil {
                    self.agents = self.liveLocalAgents
                    if self.projects != nextLocalProjects { self.projects = nextLocalProjects }
                    if !self.liveLocalAgents.isEmpty {
                        self.generatedAt = Date(); self.state = .ready
                    } else {
                        self.generatedAt = nil; self.state = .error(error.localizedDescription)
                    }
                }
            }
        }
    }

    func open(_ agent: AgentRecord) {
        open(agent, profile: activeProfile)
    }

    func open(_ agent: AgentRecord, onProfileID profileID: UUID?) {
        let targetProfile = profileID.flatMap { id in profiles.first(where: { $0.id == id }) }
        open(agent, profile: targetProfile)
    }

    func openFleetEvent(_ event: FleetEvent) {
        fleetEvents.markRead(event.id)
        if let route = event.route {
            openNotification(route)
        } else if let record = event.agentRecord {
            open(record, onProfileID: event.profileID)
        }
    }

    func openDesktop() {
        do {
            var destination: ConnectionSettings
            if let activeProfile { destination = activeProfile }
            else {
                destination = try MacConnectionStore.loadCLIProfile(from: resolvedCLISettingsURL,
                    environment: ProcessInfo.processInfo.environment)
                destination.hostID = try TerminalLaunch.localHostId()
            }
            if let existing = desktops[destination.id], existing.session.profile == destination {
                existing.present(); return
            }
            desktops[destination.id]?.close()
            let controller = MacRemoteDesktopWindow(profile: destination)
            let id = destination.id
            controller.onClose = { [weak self, weak controller] in
                if self?.desktops[id] === controller { self?.desktops.removeValue(forKey: id) }
            }
            desktops[id] = controller
            controller.present()
        } catch { showNotificationError("无法读取本机 Host 的连接信息，请先选择已配置的 Host，或在设置中开启本机服务。") }
    }

    func openProxyBrowser() {
        do {
            var destination: ConnectionSettings
            if let activeProfile { destination = activeProfile }
            else {
                destination = try MacConnectionStore.loadCLIProfile(from: resolvedCLISettingsURL,
                    environment: ProcessInfo.processInfo.environment)
                destination.hostID = try TerminalLaunch.localHostId()
            }
            MacRemoteBrowserWindow.present(profile: destination)
        } catch { showNotificationError("无法读取当前 Host 的连接信息，请先选择已配置的 Host，或在设置中开启本机服务。") }
    }

    func prepareNewSession(initialDirectory: String? = nil) {
        guard sessionCreator?.phase != .creating else { return }
        sessionCreator?.cancel(); sessionCreator = nil; sessionCreationError = nil
        do {
            let destination: ConnectionSettings
            if let activeProfile { destination = activeProfile }
            else {
                var local = try MacConnectionStore.loadCLIProfile(from: resolvedCLISettingsURL,
                    environment: ProcessInfo.processInfo.environment)
                local.hostID = try TerminalLaunch.localHostId()
                guard !local.hostID.isEmpty else { throw TerminalLaunch.LaunchError.invalidIdentity }
                destination = local
            }
            let creator = MacSessionCreation(profile: destination, sourceName: sourceName)
            if let dir = initialDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
                creator.directory = dir
            }
            // Capture the destination now; changing tabs cannot redirect the result.
            creator.onCreated = { [weak self, weak creator] record in
                guard let self, let session = creator?.takeCreatedSession() else { return }
                if self.activeProfile?.id == destination.id {
                    self.agents = AgentRecord.prioritized(self.agents.filter { $0.id != record.id } + [record])
                }
                let key = MacConnectionCatalog.terminalKey(profileID: destination.id, sessionID: record.sessionId)
                if SessionWindowMode.load() == .navigator {
                    let navigator = self.sessionNavigator()
                    navigator.expect(key: key, profileID: destination.id, agent: record)
                    navigator.insert(session)
                } else { self.present(TerminalWindowController(session: session), key: key) }
                self.refresh()
            }
            sessionCreator = creator
        } catch {
            sessionCreationError = "无法读取本机 Host 的连接信息。请在设置中配置 CLI 与 Host，或选择已连接的 Host 标签后新建。"
        }
    }

    func openNotification(_ route: MacNotificationRoute) {
        do {
            let profile = try route.resolve(in: profiles)
            var target = route.agent
            if profile == nil {
                let records = try loadLocalAgents == nil
                    ? JSONDecoder().decode(AgentContextSnapshot.self, from: Data(contentsOf: contextURL)).records
                    : liveLocalAgents
                guard let record = records.first(where: route.matches) else {
                    throw MacNotificationRoute.Failure("此通知的会话已结束或已更换，请从会话列表打开。")
                }
                target = record
            }
            selectProfile(profile?.id)
            open(target, profile: profile, route: route)
        } catch {
            showNotificationError(error is MacNotificationRoute.Failure ? error.localizedDescription : "无法读取此通知的本机会话，请检查 Host 是否在线。")
        }
    }

    private func showNotificationError(_ message: String) {
        notificationError = message
        guard servicesEnabled else { return }
        // Notifications can be clicked while every app window is closed.
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法打开通知中的会话"
            alert.informativeText = message
            alert.runModal()
        }
    }

    private func open(_ agent: AgentRecord, profile: ConnectionSettings?, route: MacNotificationRoute? = nil) {
        let key = MacConnectionCatalog.terminalKey(profileID: profile?.id, sessionID: agent.sessionId)
        let navigatorMode = SessionWindowMode.load() == .navigator
        if navigatorMode {
            let navigator = sessionNavigator()
            if navigator.reveal(key: key, connection: profile, route: route) { return }
            navigator.expect(key: key, profileID: profile?.id, agent: agent)
        } else {
            if let existing = terminals[key], !existing.usesConnection(profile) {
                existing.close(); terminals.removeValue(forKey: key)
            }
            if let existing = terminals[key] {
                existing.openFromNotification(route)
                existing.present()
                return
            }
        }
        guard openingSessions.insert(key).inserted else { return }
        Task {
            defer { openingSessions.remove(key) }
            do {
                let session = try await makeSession(agent, profile: profile, route: route)
                // The mode may have changed while the session was prepared.
                if SessionWindowMode.load() == .navigator {
                    let navigator = sessionNavigator()
                    if !navigatorMode { navigator.expect(key: key, profileID: profile?.id, agent: agent) }
                    navigator.insert(session)
                } else { present(TerminalWindowController(session: session), key: key) }
            } catch {
                if SessionWindowMode.load() == .navigator, let navigator {
                    navigator.fail(key: key, message: error.localizedDescription)
                    return
                }
                let alert = NSAlert()
                alert.messageText = "Unable to open terminal"
                alert.informativeText = error.localizedDescription
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    private func makeSession(_ agent: AgentRecord, profile: ConnectionSettings?,
                             route: MacNotificationRoute?) async throws -> TerminalSessionController {
        let launch: TerminalLaunch? = profile == nil ? try await Task.detached {
            if agent.source == "herdr" {
                let paneId = try HerdrTerminalIdentity.paneId(sessionId: agent.sessionId, recordedPaneId: agent.paneId)
                return try HerdrTerminalIdentity.launch(paneId: paneId)
            }
            let detection = CLIInstallation(home: FileManager.default.homeDirectoryForCurrentUser).inspect()
            guard let cli = detection.cli else { throw CLIInstallationError(message: detection.summary) }
            return try TerminalLaunch(sessionId: agent.sessionId, hostId: TerminalLaunch.localHostId(), cli: cli)
        }.value : nil
        var chatProfile = profile ?? cliConnection()
        if profile == nil { chatProfile?.hostID = (try? TerminalLaunch.localHostId()) ?? "" }
        // A local list must never discover an arbitrary remote Host for chat.
        if profile == nil && chatProfile?.hostID.isEmpty != false { chatProfile = nil }
        return TerminalSessionController(agent: agent, launch: launch, connection: profile, notificationRoute: route,
            chatConnection: chatProfile, preference: SessionUIPreference.load())
    }

    private func present(_ controller: TerminalWindowController, key: String) {
        controller.onClose = { [weak self, weak controller] in
            // A window replaced under the same key must not remove its successor.
            if self?.terminals[key] === controller { self?.terminals.removeValue(forKey: key) }
        }
        terminals[key] = controller
        controller.present()
    }

    private func sessionNavigator() -> SessionNavigatorController {
        if let navigator { return navigator }
        let created = SessionNavigatorController(model: self)
        navigator = created
        return created
    }

    /// The navigator window, for the list's window button in navigator mode.
    func showSessionNavigator() { sessionNavigator().present() }

    /// Applies the session window mode now. Open sessions move between their own
    /// windows and the navigator with their connection, draft and screen; no
    /// Agent restarts and nothing reconnects.
    func applySessionWindowMode() {
        switch SessionWindowMode.load() {
        case .navigator:
            // Back to front, so the window the user was looking at stays on screen.
            let order = NSApp.orderedWindows
            func depth(_ controller: TerminalWindowController) -> Int {
                controller.window.flatMap { order.firstIndex(of: $0) } ?? .max
            }
            let windows = terminals.values.sorted { depth($0) > depth($1) }
            guard !windows.isEmpty else { return }
            let navigator = sessionNavigator()
            navigator.adopt(windows.map { $0.releaseSession() })
            navigator.present()
        case .standalone:
            // Only the session on screen becomes a window; the others were out of
            // sight and only detach, as closing the navigator does.
            guard let session = navigator?.releaseVisible() else { return }
            present(TerminalWindowController(session: session),
                    key: MacConnectionCatalog.terminalKey(profileID: session.connection?.id, sessionID: session.agent.sessionId))
        }
    }

    func selectProfile(_ id: UUID?) {
        guard !loadingConnections else { return }
        guard id == nil || profiles.contains(where: { $0.id == id }) else { return }
        localRefresh?.cancel(); localRefresh = nil
        remote?.disconnect(); remote = nil; remoteReady = false
        topology = nil
        canClearHostIDAndRediscover = false
        localOnlyRelayNotice = false
        activeProfileID = id
        if servicesEnabled { UserDefaults.standard.set(id?.uuidString ?? "local", forKey: "activeMacConnection") }
        agents = []; generatedAt = nil; state = .loading
        projects = id == nil ? liveLocalProjects : []
        availableProjectDirectories = []
        availableProjectWorkspaces = []
        projectMutationError = nil
        phoneHubOnline = false; phoneHubStatus = id == nil ? "Checking Phone / Watch Hub" : "正在连接"
        retryAt = .distantPast; remoteConsecutiveFailures = 0; lastPhoneProbeAt = .distantPast
        refresh()
    }

    /// Test & snapshot hook for rendering topology UI without a live relay socket.
    func applyPreviewTopology(_ topology: RelayTopology?, activeProfileID: UUID? = nil, status: String? = nil, online: Bool? = nil) {
        if let activeProfileID { self.activeProfileID = activeProfileID }
        self.topology = topology
        if let status { self.phoneHubStatus = status }
        if let online { self.phoneHubOnline = online }
    }

    @discardableResult func saveProfile(_ profile: ConnectionSettings, connect: Bool = true) throws -> ConnectionSettings {
        try requireLoadedConnections()
        let normalized = profile.normalized()
        if let error = normalized.validationError { throw NSError(domain: "Connection", code: 1, userInfo: [NSLocalizedDescriptionKey: error]) }
        if MacConnectionCatalog.isLocalHost(normalized.hostID, localHostID: localHostID) {
            throw NSError(domain: "Connection", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "这是本机的 Host ID（已内置在「本机」标签中），无需添加为远端连接。若要通过此中转发现其他电脑，请清空 Host ID 后保存。"
            ])
        }
        let upserted = ConnectionProfileState(profiles: profiles, activeID: activeProfileID).upserting(normalized)
        let next = MacConnectionCatalog.sanitizing(upserted, localHostID: localHostID)
        do { try connectionStore.save(next.profiles) }
        catch { AppDiagnostics.shared.record("configuration.save_failed", AppDiagnostics.error(error)); throw error }
        profiles = next.profiles; settingsError = nil
        AppDiagnostics.shared.record("configuration.saved", AppDiagnostics.connection(normalized))
        if connect { selectProfile(next.activeID) }
        return next.active ?? normalized
    }

    func connectTopologyHost(_ hostID: String, using base: ConnectionSettings, topology: RelayTopology?) throws {
        if MacConnectionCatalog.isLocalHost(hostID, localHostID: localHostID) {
            selectProfile(nil)
            return
        }
        var candidate = base
        candidate.profileID = profiles.first(where: { !$0.hostID.isEmpty && $0.hostID == hostID })?.id ?? UUID()
        candidate.hostID = hostID
        candidate.origin = .manual
        if let node = topology?.nodes.first(where: { $0.role == .host && $0.hostId == hostID }) { candidate.hostName = node.name }
        try saveProfile(candidate)
    }

    @discardableResult
    func clearActiveHostIDAndRediscover() throws -> ConnectionSettings? {
        guard var profile = activeProfile else { return nil }
        guard !profile.hostID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            refresh()
            return profile
        }
        profile.hostID = ""
        canClearHostIDAndRediscover = false
        localOnlyRelayNotice = false
        return try saveProfile(profile, connect: true)
    }

    @discardableResult
    func switchProfileRoute(_ id: UUID, to route: ConnectionRoute) throws -> ConnectionSettings {
        guard let existing = profiles.first(where: { $0.id == id }) else {
            throw NSError(domain: "Connection", code: 4, userInfo: [NSLocalizedDescriptionKey: "未找到该连接源。"])
        }
        let switched = existing.switchingRoute(to: route)
        return try saveProfile(switched, connect: activeProfileID == id)
    }

    func markProfileReachable(_ id: UUID, reachable: Bool) {
        if reachable { reachableProfileIDs.insert(id) }
        else { reachableProfileIDs.remove(id) }
    }

    func removalRisk(for id: UUID) -> RemovalRisk {
        guard let target = profiles.first(where: { $0.id == id }) else { return .safe }
        let others = profiles.filter { $0.id != id }
        if others.isEmpty { return .lastConnection }
        if reachableProfileIDs.contains(id) && others.allSatisfy({ !reachableProfileIDs.contains($0.id) }) {
            return .lastReachableConnection
        }
        if target.origin == .manual && others.allSatisfy({ $0.origin == .discovered }) {
            return .lastManualConnection
        }
        return .safe
    }

    func removeProfile(_ id: UUID, force: Bool = false) throws {
        try requireLoadedConnections()
        let risk = removalRisk(for: id)
        if !force && risk != .safe {
            throw RemovalError.lastUsableConnection(risk)
        }
        let next = profiles.filter { $0.id != id }
        try connectionStore.save(next)
        profiles = next
        reachableProfileIDs.remove(id)
        // Disconnect only this app's windows for the removed connection.
        for key in Array(terminals.keys) where key.hasPrefix(id.uuidString + ":") {
            terminals[key]?.close(); terminals.removeValue(forKey: key)
        }
        navigator?.closeSessions(profileID: id)
        if activeProfileID == id { selectProfile(nil) }
        fleetEvents.removeHost(hostKey: id.uuidString)
        if servicesEnabled { peer.refresh(profiles: profiles) }
        refreshNotificationMonitoring()
        settingsError = nil
    }

    private func requireLoadedConnections() throws {
        if loadingConnections { throw NSError(domain: "Connection", code: 2, userInfo: [NSLocalizedDescriptionKey: "正在等待读取钥匙串中的连接，请解锁 Mac 并处理钥匙串提示。内网服务可独立运行。"]) }
    }

    private func cliConnection() -> ConnectionSettings? {
        try? MacConnectionStore.loadCLIProfile(from: resolvedCLISettingsURL, environment: ProcessInfo.processInfo.environment)
    }

    private var resolvedCLISettingsURL: URL {
        let environment = ProcessInfo.processInfo.environment
        return cliSettingsURL ?? environment["TB_SETTINGS"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".termbridge/settings.json")
    }

    @discardableResult
    func importCLIConnection(from file: URL? = nil) throws -> ConnectionSettings {
        // Explicit file selection must not mix that file's credentials with ambient overrides.
        let candidate = try MacConnectionStore.loadCLIProfile(from: file ?? resolvedCLISettingsURL,
            environment: file == nil ? ProcessInfo.processInfo.environment : [:])
        try saveProfile(candidate)
        return activeProfile ?? candidate
    }

    func createLocalCLIPairing() throws -> String {
        let code: String
        if let relay = ProcessInfo.processInfo.environment["TB_CLOUDFLARE_RELAY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !relay.isEmpty {
            code = try CLIPairing.createCode(hostedRelay: relay)
        } else if let active = activeProfile, active.relayURL.lowercased().hasPrefix("wss://") {
            code = try CLIPairing.createURI(
                relayURL: active.relayURL,
                hostName: MachineIdentity.computerName,
                tlsPin: active.tlsFingerprint
            )
        } else {
            throw PairingCodeError.hostedRelayNotConfigured
        }
        var profile = try PairingCode.parse(code)
        profile.hostName = MachineIdentity.computerName
        try saveProfile(profile)
        try MacConnectionStore.saveCLIProfile(profile, to: resolvedCLISettingsURL)
        return code
    }

    func exportCLIConnection() throws {
        guard let activeProfile else { return }
        try MacConnectionStore.saveCLIProfile(activeProfile, to: resolvedCLISettingsURL)
    }

    private func connect(_ settings: ConnectionSettings) {
        topology = nil
        canClearHostIDAndRediscover = false
        localOnlyRelayNotice = false
        state = .loading; remoteReady = false; phoneHubStatus = "正在连接"
        guard servicesEnabled else { return }
        let client = TermbridgeClient(
            settings: settings,
            listener: self,
            quietDiagnostics: remoteConsecutiveFailures > 0
        )
        remote = client; client.connect()
    }

    func clientIsReady(_ client: TermbridgeClient) {
        guard client === remote else { return }
        remoteReady = true
        client.sendControl(["t": .string("session_list")])
        client.sendControl([
            "t": .string("projects_list"),
            "includeSuggestions": .bool(true),
        ])
    }

    func client(_ client: TermbridgeClient, changedState value: ConnectionState) {
        guard client === remote else { return }
        switch value {
        case .failed, .disconnected:
            topology = nil
            if let id = activeProfileID { reachableProfileIDs.remove(id) }
            let reason: String
            var rawDetail = ""
            if let error = client.transportError { reason = ConnectionFailure.description(error) }
            else if case .failed(let detail) = value { rawDetail = detail; reason = ConnectionFailure.description(detail) }
            else { reason = ConnectionFailure.description("") }
            let hasBoundHost = activeProfile.map { !$0.hostID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            canClearHostIDAndRediscover = hasBoundHost && ConnectionFailure.isTargetHostUnavailable(rawDetail)
            localOnlyRelayNotice = false
            state = .error(reason + " 将自动重试。")
            agents = []; generatedAt = nil; phoneHubOnline = false; phoneHubStatus = reason
            if let profile = activeProfile {
                fleetEvents.markHostDisconnected(
                    hostKey: profile.id.uuidString,
                    hostName: profile.displayName,
                    profile: profile,
                    hostID: profile.hostID
                )
            }
            let backoff = min(45.0, 6.0 * pow(2.0, Double(min(remoteConsecutiveFailures, 3))))
            remoteConsecutiveFailures += 1
            client.disconnect(); remote = nil; remoteReady = false; retryAt = Date().addingTimeInterval(backoff)
        default: break
        }
    }

    func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
        guard client === remote else { return }
        switch message.type {
        case "relay_topology":
            topology = RelayTopology.decode(message: message)
        case "host_list_result":
            guard let base = activeProfile else { return }
            let hosts = message.hosts()
            let selected = message.string("selectedHostId") ?? base.hostID
            let localID = localHostID
            if base.hostID.isEmpty && !hosts.isEmpty && hosts.allSatisfy({ MacConnectionCatalog.isLocalHost($0.hostID, localHostID: localID) }) {
                localOnlyRelayNotice = true
                canClearHostIDAndRediscover = false
                state = .error("此中继目前只有本机在线。请切换到「本机」标签，或在其他电脑开启 Host。")
                agents = []; generatedAt = nil; phoneHubOnline = false; phoneHubStatus = "仅本机在线"
                remoteReady = false; client.disconnect(); remote = nil; retryAt = Date().addingTimeInterval(15)
                return
            }
            // Key discovery strictly by Host ID, merging multi-channel routes and excluding self.
            let next = MacConnectionCatalog.merging(
                ConnectionProfileState(profiles: profiles, activeID: activeProfileID),
                base: base, hosts: hosts, selectedHostID: selected, localHostID: localID)
            if next.profiles != profiles || next.activeID != activeProfileID {
                do { try connectionStore.save(next.profiles); profiles = next.profiles; activeProfileID = next.activeID
                    UserDefaults.standard.set(next.activeID?.uuidString, forKey: "activeMacConnection")
                } catch { settingsError = error.localizedDescription }
            }
            // If the relay auto-selected this local Mac on an anonymous discovery socket
            // while catalog merging resolved a real remote Host, reconnect pinned to that remote Host.
            if let resolvedHostID = activeProfile?.hostID, !resolvedHostID.isEmpty,
               !selected.isEmpty, resolvedHostID != selected
            {
                selectProfile(activeProfileID)
                return
            }
        case "session_list_result":
            remoteConsecutiveFailures = 0
            let nextAgents = AgentRecord.remoteRecords(message.sessions())
            agents = nextAgents
            generatedAt = Date(); state = .ready; phoneHubOnline = true
            canClearHostIDAndRediscover = false; localOnlyRelayNotice = false
            if let profile = activeProfile {
                reachableProfileIDs.insert(profile.id)
                phoneHubStatus = "已连接 · \(profile.routeSummary)"
                fleetEvents.ingestSnapshot(
                    hostKey: profile.id.uuidString,
                    hostName: profile.displayName,
                    profile: profile,
                    hostID: profile.hostID,
                    isLocal: false,
                    records: nextAgents,
                    localHostID: localHostIDCache
                )
                if servicesEnabled && notificationsEnabled {
                    publishTransitions(nextAgents, profile: profile)
                }
            } else {
                phoneHubStatus = "已连接 · \(sourceName)"
            }
        case "projects_list_result":
            let nextProjects = message.projects()
            let assignment = ProjectRecord.assignAgents(projects: nextProjects, agents: agents)
            projects = ProjectRecord.sortedForDisplay(nextProjects, assigned: assignment.byProjectID)
            if case .array(let dirs) = message.fields["availableDirectories"] {
                availableProjectDirectories = dirs.compactMap(\.stringValue)
            }
            if case .array(let wss) = message.fields["availableWorkspaces"] {
                availableProjectWorkspaces = wss.compactMap(\.stringValue)
            }
        case "project_mutate_result":
            if message.bool("ok") == false {
                projectMutationError = message.string("error") ?? "保存分组失败。"
            } else {
                projectMutationError = nil
                if let remote, remoteReady {
                    remote.sendControl(["t": .string("projects_list"), "includeSuggestions": .bool(true)])
                }
            }
        case "session_search_corpus_result":
            guard let profileID = activeProfileID else { return }
            if let reqID = message.string("requestId"),
               let expected = pendingQuickSearchCorpusRequestID,
               reqID != expected {
                return
            }
            pendingQuickSearchCorpusRequestID = nil
            quickSearchCorpusTask?.cancel()
            quickSearchCorpusTask = nil
            remoteSearchContents[profileID] = message.sessionSearchCorpus()
            quickSearchPanel?.setCorpusSyncing(false)
            let updated = quickSearchCorpus()
            quickSearchPanel?.applyUpdatedCorpus(
                agents: updated.agents,
                herdrContents: updated.herdrContents,
                hostTitle: updated.hostTitle
            )
        case "error":
            topology = nil
            if let id = activeProfileID { reachableProfileIDs.remove(id) }
            let raw = message.string("message") ?? ""
            let reason = ConnectionFailure.description(raw)
            let hasBoundHost = activeProfile.map { !$0.hostID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            canClearHostIDAndRediscover = hasBoundHost && ConnectionFailure.isTargetHostUnavailable(raw)
            localOnlyRelayNotice = false
            state = .error(reason)
            agents = []; generatedAt = nil; phoneHubOnline = false; phoneHubStatus = reason
            if let profile = activeProfile {
                fleetEvents.markHostDisconnected(
                    hostKey: profile.id.uuidString,
                    hostName: profile.displayName,
                    profile: profile,
                    hostID: profile.hostID
                )
            }
            let cap: TimeInterval = canClearHostIDAndRediscover ? 120.0 : 60.0
            let backoff = min(cap, 10.0 * pow(2.0, Double(min(remoteConsecutiveFailures, 4))))
            remoteConsecutiveFailures += 1
            remoteReady = false; client.disconnect(); remote = nil; retryAt = Date().addingTimeInterval(backoff)
        default: break
        }
    }
    func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}

    // MARK: - Projects (Desktop Grouping)

    func loadProjectSuggestions() {
        availableProjectWorkspaces = MacLocalProjectStore.discoverWorkspaces(from: agents)
        if activeProfileID == nil {
            let store = localProjectStore
            Task.detached(priority: .utility) {
                let dirs = store.discoverDirectories()
                await MainActor.run { [weak self] in
                    guard let self, self.activeProfileID == nil else { return }
                    self.availableProjectDirectories = dirs
                }
            }
        } else if let remote, remoteReady {
            remote.sendControl([
                "t": .string("projects_list"),
                "includeSuggestions": .bool(true),
            ])
        }
    }

    @discardableResult
    func saveProject(_ draft: MacProjectDraft) -> String? {
        projectMutationError = nil
        let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return "分组名称不能为空。" }

        if activeProfileID == nil {
            do {
                _ = try localProjectStore.upsert(draft, agents: agents)
                let refreshed = localProjectStore.loadIfChanged(agents: agents)
                liveLocalProjects = refreshed
                projects = refreshed
                return nil
            } catch {
                let msg = error.localizedDescription
                projectMutationError = msg
                return msg
            }
        }

        guard let remote, remoteReady else {
            return "当前远端 Host 未连接，无法保存分组。"
        }
        // Detach explicitly claimed sessions from sibling projects on remote Host so
        // 3-tier exclusive ownership moves cleanly without stale duplicates.
        let claimed = Set(draft.sessionIds)
        if !claimed.isEmpty {
            for sibling in projects where sibling.id != draft.id {
                let overlap = sibling.sessionIds.filter { claimed.contains($0) }
                if !overlap.isEmpty {
                    remote.sendControl([
                        "t": .string("project_upsert"),
                        "requestId": .string("mac-proj-detach-\(UUID().uuidString)"),
                        "id": .string(sibling.id),
                        "name": .string(sibling.name),
                        "removeSessionIds": .array(overlap.map { .string($0) }),
                    ])
                }
            }
        }
        var payload: [String: MessagePackValue] = [
            "t": .string("project_upsert"),
            "requestId": .string("mac-proj-\(UUID().uuidString)"),
            "name": .string(trimmedName),
            "icon": .string(draft.icon),
            "color": .string(draft.color),
            "pinned": .bool(draft.pinned),
            "cwd": .string(draft.cwd.trimmingCharacters(in: .whitespacesAndNewlines)),
            "workspace": .string(draft.workspace.trimmingCharacters(in: .whitespacesAndNewlines)),
            "sessionIds": .array(draft.sessionIds.map { .string($0) }),
            "notes": .string(draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)),
        ]
        if let id = draft.id, !id.isEmpty {
            payload["id"] = .string(id)
        }
        guard remote.sendControl(payload) else {
            return "发送保存请求失败，请检查网络连接。"
        }
        return nil
    }

    func moveSession(_ sessionID: String, toProjectID targetProjectID: String?) {
        projectMutationError = nil
        if activeProfileID == nil {
            do {
                let refreshed = try localProjectStore.moveSession(sessionID, toProjectID: targetProjectID, agents: agents)
                liveLocalProjects = refreshed
                projects = refreshed
            } catch {
                projectMutationError = error.localizedDescription
            }
            return
        }

        guard let remote, remoteReady else { return }
        for sibling in projects where sibling.id != targetProjectID && sibling.sessionIds.contains(sessionID) {
            remote.sendControl([
                "t": .string("project_upsert"),
                "requestId": .string("mac-proj-rm-\(UUID().uuidString)"),
                "id": .string(sibling.id),
                "name": .string(sibling.name),
                "removeSessionIds": .array([.string(sessionID)]),
            ])
        }
        if let targetProjectID, let target = projects.first(where: { $0.id == targetProjectID }) {
            remote.sendControl([
                "t": .string("project_upsert"),
                "requestId": .string("mac-proj-add-\(UUID().uuidString)"),
                "id": .string(target.id),
                "name": .string(target.name),
                "addSessionIds": .array([.string(sessionID)]),
            ])
        }
    }

    func toggleProjectPinned(_ project: ProjectRecord) {
        projectMutationError = nil
        if activeProfileID == nil {
            do {
                let refreshed = try localProjectStore.togglePinned(id: project.id, agents: agents)
                liveLocalProjects = refreshed
                projects = refreshed
            } catch {
                projectMutationError = error.localizedDescription
            }
            return
        }
        guard let remote, remoteReady else { return }
        remote.sendControl([
            "t": .string("project_upsert"),
            "requestId": .string("mac-proj-pin-\(UUID().uuidString)"),
            "id": .string(project.id),
            "name": .string(project.name),
            "pinned": .bool(!project.pinned),
        ])
    }

    func deleteProject(id: String) {
        projectMutationError = nil
        if activeProfileID == nil {
            do {
                let refreshed = try localProjectStore.delete(id: id, agents: agents)
                liveLocalProjects = refreshed
                projects = refreshed
            } catch {
                projectMutationError = error.localizedDescription
            }
            return
        }
        guard let remote, remoteReady else { return }
        remote.sendControl([
            "t": .string("project_delete"),
            "requestId": .string("mac-proj-del-\(UUID().uuidString)"),
            "id": .string(id),
        ])
    }

    func disconnectTerminals() {
        localRefresh?.cancel(); localRefresh = nil
        connectionLoad?.cancel()
        timer?.invalidate()
        fleetEvents.stopTicking()
        peer.disconnect()
        monitors.values.forEach { $0.disconnect() }; monitors.removeAll()
        remote?.disconnect()
        terminals.values.forEach { $0.disconnect() }
        navigator?.disconnectAll()
        desktops.values.forEach { $0.session.close() }
        globalHotKey?.unregister()
        globalAgentPanel?.hide()
        globalAgent.shutdown()
    }

    func copySessionId(_ agent: AgentRecord) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(agent.sessionId, forType: .string)
    }

    private var notificationsEnabled: Bool {
        UserDefaults.standard.object(forKey: "agentNotificationsEnabled") as? Bool != false
    }

    func refreshNotificationPreferences() {
        guard servicesEnabled else { return }
        self.notifications.refreshPermission(requestIfNeeded: notificationsEnabled)
        refreshNotificationMonitoring()
    }

    private func refreshNotificationMonitoring() {
        guard servicesEnabled else { return }
        if !notificationsEnabled {
            transitions.remove(scope: "local")
        }
        // Keep background monitors for all NON-active remote profiles (the active profile already
        // streams through `remote`, eliminating duplicate WebSockets while monitoring every Mac).
        for (id, monitor) in Array(monitors) {
            if id == activeProfileID || !profiles.contains(monitor.profile) {
                monitor.disconnect(); monitors.removeValue(forKey: id)
                if !profiles.contains(monitor.profile) {
                    transitions.remove(scope: id.uuidString)
                }
            }
        }
        if loadLocalAgents == nil, let loaded = contextSnapshotCache.loadIfChanged(from: contextURL) {
            localSearchContents = loaded.searchContents
            let localRecords = AgentRecord.prioritized(loaded.snapshot.records)
            fleetEvents.ingestSnapshot(
                hostKey: "local",
                hostName: "本机",
                profile: nil,
                hostID: localHostIDCache,
                isLocal: true,
                records: localRecords,
                localHostID: localHostIDCache
            )
            if notificationsEnabled {
                publishTransitions(localRecords, profile: nil)
            }
        }
        for profile in profiles where profile.id != activeProfileID && monitors[profile.id] == nil {
            let monitor = MacHostMonitor(profile: profile)
            monitor.onSnapshot = { [weak self] records in
                guard let self, self.profiles.contains(profile) else { return }
                self.reachableProfileIDs.insert(profile.id)
                self.fleetEvents.ingestSnapshot(
                    hostKey: profile.id.uuidString,
                    hostName: profile.displayName,
                    profile: profile,
                    hostID: profile.hostID,
                    isLocal: false,
                    records: records,
                    localHostID: self.localHostIDCache
                )
                if self.notificationsEnabled {
                    self.publishTransitions(records, profile: profile)
                }
            }
            monitor.onDisconnected = { [weak self] in
                guard let self, self.profiles.contains(profile) else { return }
                self.reachableProfileIDs.remove(profile.id)
                self.fleetEvents.markHostDisconnected(
                    hostKey: profile.id.uuidString,
                    hostName: profile.displayName,
                    profile: profile,
                    hostID: profile.hostID
                )
            }
            monitor.onHosts = { [weak self] hosts, selected in
                guard let self, self.profiles.contains(profile) else { return }
                let next = MacConnectionCatalog.merging(
                    ConnectionProfileState(profiles: self.profiles, activeID: self.activeProfileID),
                    base: profile, hosts: hosts, selectedHostID: selected, localHostID: self.localHostID)
                guard next.profiles != self.profiles else { return }
                do {
                    try self.connectionStore.save(next.profiles)
                    // Background discovery must never select another tab.
                    self.profiles = next.profiles
                } catch { self.settingsError = error.localizedDescription }
            }
            monitors[profile.id] = monitor
        }
        for monitor in Array(monitors.values) { monitor.refresh() }
    }

    private func publishTransitions(_ next: [AgentRecord], profile: ConnectionSettings?) {
        for agent in transitions.changes(next, scope: profile?.id.uuidString ?? "local") {
            notifications.deliver(MacNotificationCoordinator.request(agent: agent, profile: profile))
        }
    }

    private func probePhoneHub() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.runAndCapture("/bin/zsh", ["-lc", "tb peer info"], timeout: 4)
            let status = Self.describePhoneHub(exitCode: result.exitCode, output: result.output)
            DispatchQueue.main.async {
                guard self?.activeProfileID == nil else { return }
                self?.phoneHubOnline = result.exitCode == 0
                self?.phoneHubStatus = status
            }
        }
    }

    nonisolated static func describePhoneHub(exitCode: Int32, output: String) -> String {
        if exitCode == 0 { return "Phone / Watch Hub online" }
        let normalized = output.lowercased()
        if normalized.contains("no client attached") || normalized.contains("no app device") {
            return "Phone / Watch Hub offline"
        }
        return "Host bridge unavailable"
    }

    nonisolated private static func runAndCapture(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval
    ) -> (exitCode: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, "") }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, output)
    }
}

private extension Sequence {
    func count(where predicate: (Element) throws -> Bool) rethrows -> Int {
        try reduce(into: 0) { count, element in
            if try predicate(element) { count += 1 }
        }
    }
}

/// Avoids re-reading and re-decoding multi-MB `context.json` every 3 seconds when untouched on disk.
private final class ContextSnapshotCache: @unchecked Sendable {
    struct Loaded: Sendable {
        let snapshot: AgentContextSnapshot
        let searchContents: [String: String]
    }

    private struct RawSearchEnvelope: Decodable {
        struct HistoryEntry: Decodable {
            let summary: String?
        }
        struct Entry: Decodable {
            let sessionId: String
            let context: String?
            let lastCompletionSummary: String?
            let history: [HistoryEntry]?
        }
        struct UserMessage: Decodable {
            let sessionId: String?
            let text: String?
        }
        let records: [Entry]
        let userMessages: [UserMessage]?
    }

    private let lock = NSLock()
    private var cachedURL: URL?
    private var cachedModifiedAt: Date?
    private var cachedSize: Int?
    private var cachedInode: UInt64?
    private var cachedLoaded: Loaded?

    func loadIfChanged(from url: URL) -> Loaded? {
        try? loadRequired(from: url)
    }

    func loadRequired(from url: URL) throws -> Loaded {
        // Use FileManager.attributesOfItem rather than URL.resourceValues so cached URL metadata
        // never hides an updated context.json written atomically via rename().
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let modifiedAt = attrs[.modificationDate] as? Date
        let size = (attrs[.size] as? NSNumber)?.intValue
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        if let hit = lock.withLock({ () -> Loaded? in
            guard cachedURL == url, cachedModifiedAt == modifiedAt, cachedSize == size, cachedInode == inode else { return nil }
            return cachedLoaded
        }) {
            return hit
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AgentContextSnapshot.self, from: data)
        var searchContents: [String: String] = [:]
        if let envelope = try? decoder.decode(RawSearchEnvelope.self, from: data) {
            searchContents.reserveCapacity(envelope.records.count)
            var userMessagesBySession: [String: [String]] = [:]
            for msg in envelope.userMessages ?? [] {
                guard let sid = msg.sessionId, !sid.isEmpty,
                      let text = msg.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    continue
                }
                userMessagesBySession[sid, default: []].append(text)
            }
            for entry in envelope.records {
                let historySummaries = (entry.history ?? [])
                    .suffix(8)
                    .compactMap { $0.summary?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let promptLines = (userMessagesBySession[entry.sessionId] ?? []).suffix(8)
                let parts = ([entry.lastCompletionSummary, entry.context]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }) + historySummaries + promptLines
                if !parts.isEmpty {
                    let combined = parts.joined(separator: "\n")
                    searchContents[entry.sessionId] = combined.count > 16_000
                        ? String(combined.suffix(16_000))
                        : combined
                }
            }
        }
        let loaded = Loaded(snapshot: decoded, searchContents: searchContents)
        lock.withLock {
            cachedURL = url
            cachedModifiedAt = modifiedAt
            cachedSize = size
            cachedInode = inode
            cachedLoaded = loaded
        }
        return loaded
    }
}
