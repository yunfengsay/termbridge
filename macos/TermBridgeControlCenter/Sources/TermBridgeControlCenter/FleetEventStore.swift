import Foundation

/// Cross-device session & host lifecycle event categories surfaced in the Global Agent HUD.
enum FleetEventKind: String, Codable, Equatable, Sendable {
    case attention
    case error
    case completed
    case stalled
    case hostOffline
    case hostOnline

    var severity: FleetEventSeverity {
        switch self {
        case .attention, .error: return .high
        case .stalled, .completed: return .medium
        case .hostOffline, .hostOnline: return .low
        }
    }

    var isActionableKind: Bool {
        switch self {
        case .attention, .error, .stalled: return true
        case .completed, .hostOffline, .hostOnline: return false
        }
    }
}

enum FleetEventSeverity: Int, Comparable, Sendable {
    case low = 0
    case medium = 1
    case high = 2

    static func < (lhs: FleetEventSeverity, rhs: FleetEventSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Immutable UI + context record for a single cross-device event.
struct FleetEvent: Identifiable, Equatable, Sendable {
    let id: UUID
    let hostKey: String
    let hostName: String
    let profileID: UUID?
    let hostID: String?
    let isLocal: Bool
    let sessionId: String?
    let workspace: String?
    let paneId: String?
    let agentName: String?
    var kind: FleetEventKind
    var summary: String
    var occurredAt: Date
    var bannerExpiresAt: Date?
    var retentionExpiresAt: Date?
    var isRead: Bool
    var isDismissedFromBanner: Bool
    var isResolved: Bool
    var escalatedAttention: Bool
    var stalledMinutes: Int?
    var route: MacNotificationRoute?
    var agentRecord: AgentRecord?

    var isActionable: Bool {
        !isResolved && kind.isActionableKind
    }

    func isBannerActive(at now: Date) -> Bool {
        guard !isDismissedFromBanner && !isResolved else { return false }
        if let exp = bannerExpiresAt, now >= exp { return false }
        return true
    }

    var displayTarget: String {
        let base = workspace?.nilIfEmpty ?? agentName?.nilIfEmpty ?? sessionId ?? hostName
        if let pane = paneId, !pane.isEmpty, !base.contains(pane) {
            return "\(base) (\(pane))"
        }
        return base
    }

    var statusLabel: String {
        switch kind {
        case .attention:
            return escalatedAttention ? "确认超时" : "等待确认"
        case .error:
            return "执行出错"
        case .completed:
            return "已完成"
        case .stalled:
            if let mins = stalledMinutes, mins > 0 { return "卡住 \(mins)m" }
            return "疑似卡住"
        case .hostOffline:
            return "已离线"
        case .hostOnline:
            return "已重连"
        }
    }

    func relativeTimeText(at now: Date = Date()) -> String {
        let delta = max(0, Int(now.timeIntervalSince(occurredAt)))
        if delta < 10 { return "刚刚" }
        if delta < 60 { return "\(delta)秒前" }
        if delta < 3600 { return "\(delta / 60)分钟前" }
        return "\(delta / 3600)小时前"
    }

    /// Targeted prompt inserted when the user clicks "让助手查" on an event.
    var defaultAskPrompt: String {
        let hostPrefix = isLocal ? "本机" : "远端设备「\(hostName)」"
        switch kind {
        case .completed:
            return "查看\(hostPrefix)上 \(displayTarget) 刚完成的结果，帮我验收产出并总结关键改动。"
        case .attention:
            return "读取\(hostPrefix)上 \(displayTarget) 当前等待确认的终端提示，告诉我它在等什么以及是否安全放行。"
        case .error:
            return "排查\(hostPrefix)上 \(displayTarget) 的报错输出，给出原因和修复建议。"
        case .stalled:
            let mins = stalledMinutes.map { "\($0) 分钟" } ?? "较长时间"
            return "检查\(hostPrefix)上 \(displayTarget) 已连续 \(mins)无新进展的终端输出，判断是正常耗时任务还是卡住。"
        case .hostOffline:
            return "检查远端设备「\(hostName)」离线原因（用 tb topology / tb peer list 确认在线状态）。"
        case .hostOnline:
            return "确认远端设备「\(hostName)」重连后的运行中 Agent 状态。"
        }
    }
}

/// Latest live snapshot for one monitored Host (local Mac or configured remote profile).
struct HostFleetSnapshot: Identifiable, Equatable {
    let hostKey: String
    let profileID: UUID?
    let hostID: String?
    var hostName: String
    let isLocal: Bool
    var agents: [AgentRecord]
    var isOnline: Bool
    var updatedAt: Date

    var id: String { hostKey }
    var workingCount: Int { agents.filter(\.isWorking).count }
    var attentionCount: Int { agents.filter(\.needsAttention).count }
}

/// Isolated cross-device event hub & multi-host snapshot aggregator.
/// Subscribed only by event badges, the live event banner strip, and the Events/Tasks panes,
/// keeping composer typing and chat streaming completely decoupled from 3s multi-host polling.
@MainActor
final class FleetEventStore: ObservableObject {
    static let stalledMinutesDefaultsKey = "fleetEvents.stalledMinutes"
    static let stalledThresholdChoices: [Int] = [5, 10, 15, 30, 0]

    @Published private(set) var events: [FleetEvent] = []
    @Published private(set) var hostSnapshots: [HostFleetSnapshot] = []
    @Published private(set) var bannerEvent: FleetEvent?
    @Published private(set) var activeBannerCount: Int = 0
    @Published private(set) var unreadCount: Int = 0
    @Published private(set) var actionableCount: Int = 0
    @Published private(set) var stalledThresholdMinutes: Int

    let completionDebounceSeconds: TimeInterval
    let attentionEscalationSeconds: TimeInterval
    let completedBannerTTL: TimeInterval
    let completedRetentionTTL: TimeInterval
    let errorBannerTTL: TimeInterval
    let hostEventBannerTTL: TimeInterval
    let hostEventRetentionTTL: TimeInterval
    let hostOfflineGraceSeconds: TimeInterval
    let maxRetainedEvents: Int

    private struct SessionBaseline {
        var status: String
        var preview: String?
        var statusChangedAt: TimeInterval
        var lastActivityAt: Date
        var attentionSince: Date?
        var pendingCompletionSince: Date?
        var pendingCompletionRecord: AgentRecord?
        var pendingCompletionProfile: ConnectionSettings?
        var pendingCompletionHostName: String?
        var pendingCompletionHostID: String?
        var pendingCompletionIsLocal: Bool
        var stalledEmitted: Bool
        var latestRecord: AgentRecord
        var latestProfile: ConnectionSettings?
        var latestHostName: String
        var latestHostID: String?
        var latestIsLocal: Bool
    }

    private struct HostOfflineTracker {
        var since: Date
        var hostName: String
        var profileID: UUID?
        var hostID: String?
        var emitted: Bool
    }

    private var snapshotsByHost: [String: HostFleetSnapshot] = [:]
    private var baselinesByHost: [String: [String: SessionBaseline]] = [:]
    private var offlineByHost: [String: HostOfflineTracker] = [:]
    private var tickTimer: Timer?
    private let userDefaults: UserDefaults?

    private static let workingStatuses: Set<String> = ["working", "running", "active"]
    private static let attentionOnlyStatuses: Set<String> = ["waiting", "approval", "blocked"]
    private static let errorStatuses: Set<String> = ["failed", "error"]
    private static let completableSourceStatuses: Set<String> = ["working", "running", "active", "waiting", "approval", "blocked"]

    init(
        stalledThresholdMinutes: Int? = nil,
        completionDebounceSeconds: TimeInterval = 1.5,
        attentionEscalationSeconds: TimeInterval = 120,
        completedBannerTTL: TimeInterval = 45,
        completedRetentionTTL: TimeInterval = 30 * 60,
        errorBannerTTL: TimeInterval = 180,
        hostEventBannerTTL: TimeInterval = 15,
        hostEventRetentionTTL: TimeInterval = 15 * 60,
        hostOfflineGraceSeconds: TimeInterval = 15,
        maxRetainedEvents: Int = 50,
        userDefaults: UserDefaults? = .standard
    ) {
        self.userDefaults = userDefaults
        if let explicit = stalledThresholdMinutes {
            self.stalledThresholdMinutes = explicit
        } else if let defaults = userDefaults, defaults.object(forKey: Self.stalledMinutesDefaultsKey) != nil {
            self.stalledThresholdMinutes = defaults.integer(forKey: Self.stalledMinutesDefaultsKey)
        } else {
            self.stalledThresholdMinutes = 10
        }
        self.completionDebounceSeconds = completionDebounceSeconds
        self.attentionEscalationSeconds = attentionEscalationSeconds
        self.completedBannerTTL = completedBannerTTL
        self.completedRetentionTTL = completedRetentionTTL
        self.errorBannerTTL = errorBannerTTL
        self.hostEventBannerTTL = hostEventBannerTTL
        self.hostEventRetentionTTL = hostEventRetentionTTL
        self.hostOfflineGraceSeconds = hostOfflineGraceSeconds
        self.maxRetainedEvents = maxRetainedEvents
    }

    deinit {
        tickTimer?.invalidate()
    }

    func startTicking() {
        guard tickTimer == nil else { return }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick(now: Date())
            }
        }
    }

    func stopTicking() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    func setStalledThresholdMinutes(_ minutes: Int, now: Date = Date()) {
        let clamped = max(0, minutes)
        guard clamped != stalledThresholdMinutes else { return }
        stalledThresholdMinutes = clamped
        userDefaults?.set(clamped, forKey: Self.stalledMinutesDefaultsKey)
        if clamped == 0 {
            resolveAllStalledEvents()
        }
        tick(now: now)
    }

    /// Ingests a live snapshot from local Mac (`profile == nil`) or a remote Host profile.
    func ingestSnapshot(
        hostKey: String,
        hostName: String,
        profile: ConnectionSettings?,
        hostID: String?,
        isLocal: Bool,
        records: [AgentRecord],
        localHostID: String? = nil,
        now: Date = Date()
    ) {
        // Deduplicate if a configured remote profile points to this very same local Mac.
        if !isLocal,
           let hid = hostID?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty,
           let lid = localHostID?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty,
           hid == lid,
           snapshotsByHost["local"] != nil {
            removeHost(hostKey: hostKey, now: now)
            return
        }

        // Recover host if it was marked offline.
        if let tracker = offlineByHost.removeValue(forKey: hostKey), tracker.emitted {
            resolveHostEvents(hostKey: hostKey, kind: .hostOffline)
            upsertHostEvent(
                hostKey: hostKey,
                hostName: hostName,
                profileID: profile?.id,
                hostID: hostID,
                kind: .hostOnline,
                summary: "设备「\(hostName)」已重新连上中转，会话监控已恢复。",
                now: now
            )
        }

        let presentRecords = AgentRecord.prioritized(records.filter(\.present))
        let snapshot = HostFleetSnapshot(
            hostKey: hostKey,
            profileID: profile?.id,
            hostID: hostID,
            hostName: hostName,
            isLocal: isLocal,
            agents: presentRecords,
            isOnline: true,
            updatedAt: now
        )
        snapshotsByHost[hostKey] = snapshot

        // Cold-start baseline: record initial state silently without spamming historic events.
        guard var hostBaseline = baselinesByHost[hostKey] else {
            var initial: [String: SessionBaseline] = [:]
            for record in presentRecords {
                let norm = record.status.lowercased()
                initial[record.sessionId] = SessionBaseline(
                    status: norm,
                    preview: record.preview,
                    statusChangedAt: record.statusChangedAt,
                    lastActivityAt: now,
                    attentionSince: Self.attentionOnlyStatuses.contains(norm) ? now : nil,
                    pendingCompletionSince: nil,
                    pendingCompletionRecord: nil,
                    pendingCompletionProfile: nil,
                    pendingCompletionHostName: nil,
                    pendingCompletionHostID: nil,
                    pendingCompletionIsLocal: isLocal,
                    stalledEmitted: false,
                    latestRecord: record,
                    latestProfile: profile,
                    latestHostName: hostName,
                    latestHostID: hostID,
                    latestIsLocal: isLocal
                )
            }
            baselinesByHost[hostKey] = initial
            recomputePublishedState(now: now)
            return
        }

        let liveIDs = Set(presentRecords.map(\.sessionId))

        // Sessions that disappeared: resolve pending attention/stalled alerts and drop from baseline.
        for vanishedID in Array(hostBaseline.keys) where !liveIDs.contains(vanishedID) {
            resolveSessionEvents(hostKey: hostKey, sessionId: vanishedID, kinds: [.attention, .stalled])
            hostBaseline.removeValue(forKey: vanishedID)
        }

        for record in presentRecords {
            let sid = record.sessionId
            let newStatus = record.status.lowercased()
            let prev = hostBaseline[sid]
            let prevStatus = prev?.status ?? ""

            let activityChanged = prev == nil
                || prevStatus != newStatus
                || prev?.preview != record.preview
                || (record.statusChangedAt > 0 && prev?.statusChangedAt != record.statusChangedAt)

            let lastActivityAt = activityChanged ? now : (prev?.lastActivityAt ?? now)
            var attentionSince = prev?.attentionSince
            var pendingCompletionSince = prev?.pendingCompletionSince
            var pendingRecord = prev?.pendingCompletionRecord
            var pendingProfile = prev?.pendingCompletionProfile
            var pendingHostName = prev?.pendingCompletionHostName
            var pendingHostID = prev?.pendingCompletionHostID
            var stalledEmitted = prev?.stalledEmitted ?? false

            // 1. Error transition
            if Self.errorStatuses.contains(newStatus) && prevStatus != newStatus {
                pendingCompletionSince = nil
                stalledEmitted = false
                upsertSessionEvent(
                    hostKey: hostKey,
                    hostName: hostName,
                    profile: profile,
                    hostID: hostID,
                    isLocal: isLocal,
                    record: record,
                    kind: .error,
                    summary: cleanSummary(record),
                    bannerTTL: errorBannerTTL,
                    retentionTTL: nil,
                    now: now
                )
            }
            // 2. Attention / approval / blocked transition
            else if Self.attentionOnlyStatuses.contains(newStatus) {
                pendingCompletionSince = nil
                stalledEmitted = false
                resolveSessionEvents(hostKey: hostKey, sessionId: sid, kinds: [.stalled])
                if prevStatus != newStatus {
                    attentionSince = now
                    upsertSessionEvent(
                        hostKey: hostKey,
                        hostName: hostName,
                        profile: profile,
                        hostID: hostID,
                        isLocal: isLocal,
                        record: record,
                        kind: .attention,
                        summary: cleanSummary(record),
                        bannerTTL: nil,
                        retentionTTL: nil,
                        now: now
                    )
                } else if attentionSince == nil {
                    attentionSince = now
                }
            }
            // 3. Completion transition (working/waiting -> done, or newer completion timestamp)
            else if newStatus == "done" {
                attentionSince = nil
                stalledEmitted = false
                resolveSessionEvents(hostKey: hostKey, sessionId: sid, kinds: [.attention, .stalled])
                let transitionedFromActive = prev != nil && Self.completableSourceStatuses.contains(prevStatus)
                let newerDoneTimestamp = prev != nil
                    && prevStatus == "done"
                    && record.statusChangedAt > 0
                    && prev!.statusChangedAt > 0
                    && record.statusChangedAt > prev!.statusChangedAt
                if transitionedFromActive || newerDoneTimestamp {
                    if pendingCompletionSince == nil {
                        pendingCompletionSince = now
                    }
                    pendingRecord = record
                    pendingProfile = profile
                    pendingHostName = hostName
                    pendingHostID = hostID
                } else if pendingCompletionSince != nil {
                    pendingRecord = record
                }
            }
            // 4. Working / idle / ready recovery
            else {
                attentionSince = nil
                pendingCompletionSince = nil
                resolveSessionEvents(hostKey: hostKey, sessionId: sid, kinds: [.attention])
                if Self.workingStatuses.contains(newStatus) {
                    resolveSessionEvents(hostKey: hostKey, sessionId: sid, kinds: [.error])
                    if activityChanged {
                        stalledEmitted = false
                        resolveSessionEvents(hostKey: hostKey, sessionId: sid, kinds: [.stalled])
                    }
                } else {
                    stalledEmitted = false
                    resolveSessionEvents(hostKey: hostKey, sessionId: sid, kinds: [.stalled])
                }
            }

            hostBaseline[sid] = SessionBaseline(
                status: newStatus,
                preview: record.preview,
                statusChangedAt: record.statusChangedAt,
                lastActivityAt: lastActivityAt,
                attentionSince: attentionSince,
                pendingCompletionSince: pendingCompletionSince,
                pendingCompletionRecord: pendingRecord,
                pendingCompletionProfile: pendingProfile,
                pendingCompletionHostName: pendingHostName,
                pendingCompletionHostID: pendingHostID,
                pendingCompletionIsLocal: isLocal,
                stalledEmitted: stalledEmitted,
                latestRecord: record,
                latestProfile: profile,
                latestHostName: hostName,
                latestHostID: hostID,
                latestIsLocal: isLocal
            )
        }

        baselinesByHost[hostKey] = hostBaseline
        evaluateTimeDrivenState(now: now)
        recomputePublishedState(now: now)
    }

    /// Marks a remote Host disconnected without wiping its session baseline (prevents reconnect spam).
    func markHostDisconnected(
        hostKey: String,
        hostName: String,
        profile: ConnectionSettings?,
        hostID: String?,
        now: Date = Date()
    ) {
        if var snap = snapshotsByHost[hostKey] {
            snap.isOnline = false
            snapshotsByHost[hostKey] = snap
        }
        if offlineByHost[hostKey] == nil {
            offlineByHost[hostKey] = HostOfflineTracker(
                since: now,
                hostName: hostName,
                profileID: profile?.id,
                hostID: hostID,
                emitted: false
            )
        }
        evaluateTimeDrivenState(now: now)
        recomputePublishedState(now: now)
    }

    func removeHost(hostKey: String, now: Date = Date()) {
        snapshotsByHost.removeValue(forKey: hostKey)
        baselinesByHost.removeValue(forKey: hostKey)
        offlineByHost.removeValue(forKey: hostKey)
        for idx in events.indices where events[idx].hostKey == hostKey {
            events[idx].isResolved = true
            events[idx].isDismissedFromBanner = true
        }
        recomputePublishedState(now: now)
    }

    /// Evaluates debounced completions, stalled timeouts, attention escalations, host-offline grace, and TTLs.
    func tick(now: Date = Date()) {
        evaluateTimeDrivenState(now: now)
        recomputePublishedState(now: now)
    }

    func dismissBanner(_ eventID: UUID, now: Date = Date()) {
        guard let idx = events.firstIndex(where: { $0.id == eventID }) else { return }
        events[idx].isDismissedFromBanner = true
        events[idx].isRead = true
        recomputePublishedState(now: now)
    }

    func markRead(_ eventID: UUID, now: Date = Date()) {
        guard let idx = events.firstIndex(where: { $0.id == eventID }) else { return }
        events[idx].isRead = true
        if !events[idx].kind.isActionableKind || events[idx].kind == .error {
            events[idx].isDismissedFromBanner = true
        }
        recomputePublishedState(now: now)
    }

    func markAllRead(now: Date = Date()) {
        for idx in events.indices {
            events[idx].isRead = true
            if !events[idx].isActionable {
                events[idx].isDismissedFromBanner = true
            }
        }
        recomputePublishedState(now: now)
    }

    func clearReadAndResolved(now: Date = Date()) {
        events.removeAll { $0.isResolved || ($0.isRead && !$0.isActionable) }
        recomputePublishedState(now: now)
    }

    /// Returns ordered host snapshots (active Host first, then local, then remaining remotes).
    func orderedHostSnapshots(activeProfileID: UUID?) -> [HostFleetSnapshot] {
        let activeKey = activeProfileID?.uuidString ?? "local"
        return hostSnapshots.sorted { lhs, rhs in
            if lhs.hostKey == activeKey { return true }
            if rhs.hostKey == activeKey { return false }
            if lhs.isLocal != rhs.isLocal { return lhs.isLocal }
            return lhs.hostName.localizedCaseInsensitiveCompare(rhs.hostName) == .orderedAscending
        }
    }

    /// Total live agent count across all online Hosts.
    var totalOnlineAgentCount: Int {
        hostSnapshots.filter(\.isOnline).reduce(0) { $0 + $1.agents.count }
    }

    var totalOnlineWorkingCount: Int {
        hostSnapshots.filter(\.isOnline).reduce(0) { $0 + $1.workingCount }
    }

    /// Builds a compact digest of recent cross-device events for Global Agent User Prompt injection,
    /// paired with a deterministic fingerprint (excluding volatile relative-seconds strings).
    func recentEventsDigest(limit: Int = 6, now: Date = Date()) -> (digest: String, fingerprint: String) {
        let visible = events
            .filter { !$0.isResolved || now.timeIntervalSince($0.occurredAt) < 15 * 60 }
            .prefix(limit)
        guard !visible.isEmpty else { return ("", "") }

        let fp = visible.map { ev in
            "\(ev.id.uuidString):\(ev.kind.rawValue):\(ev.isResolved ? 1 : 0):\(ev.escalatedAttention ? 1 : 0):\(ev.stalledMinutes ?? 0)"
        }.joined(separator: ";")

        let lines = visible.map { ev -> String in
            let tag: String
            switch ev.kind {
            case .completed: tag = "DONE"
            case .attention: tag = ev.escalatedAttention ? "ATTENTION_TIMEOUT" : "ATTENTION"
            case .error: tag = "ERROR"
            case .stalled: tag = "STALLED_\(ev.stalledMinutes ?? stalledThresholdMinutes)m"
            case .hostOffline: tag = "HOST_OFFLINE"
            case .hostOnline: tag = "HOST_ONLINE"
            }
            let age = ev.relativeTimeText(at: now)
            let resolvedNote = ev.isResolved ? " [已恢复]" : ""
            return "- [\(tag) \(age)\(resolvedNote)] \(ev.hostName) · \(ev.displayTarget): \(ev.summary)"
        }
        let digest = """
        [TermBridge Recent Cross-Device Events (最新 \(visible.count) 条，详情见 RECENT_EVENTS.json)]
        \(lines.joined(separator: "\n"))
        """
        return (digest, fp)
    }

    /// Serializes recent cross-device events to JSON for workspace `RECENT_EVENTS.json`.
    func recentEventsJSONData(limit: Int = 20, now: Date = Date()) -> Data? {
        let items: [[String: Any]] = events.prefix(limit).map { ev in
            var obj: [String: Any] = [
                "id": ev.id.uuidString,
                "hostName": ev.hostName,
                "isLocal": ev.isLocal,
                "kind": ev.kind.rawValue,
                "statusLabel": ev.statusLabel,
                "summary": ev.summary,
                "occurredAt": ISO8601DateFormatter().string(from: ev.occurredAt),
                "ageSeconds": max(0, Int(now.timeIntervalSince(ev.occurredAt))),
                "isResolved": ev.isResolved,
                "isRead": ev.isRead,
            ]
            if let hid = ev.hostID { obj["hostId"] = hid }
            if let sid = ev.sessionId { obj["sessionId"] = sid }
            if let ws = ev.workspace { obj["workspace"] = ws }
            if let pane = ev.paneId { obj["paneId"] = pane }
            if let mins = ev.stalledMinutes { obj["stalledMinutes"] = mins }
            return obj
        }
        let payload: [String: Any] = [
            "eventCount": items.count,
            "actionableCount": actionableCount,
            "events": items,
        ]
        return try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    }

    /// Compact summary of OTHER monitored Hosts (e.g. local Mac + other remote Macs) beyond the active Host.
    func otherHostsFleetDigest(excludingActiveProfileID: UUID?) -> String {
        let activeKey = excludingActiveProfileID?.uuidString ?? "local"
        let others = hostSnapshots
            .filter { $0.hostKey != activeKey }
            .sorted { lhs, rhs in
                if lhs.isLocal != rhs.isLocal { return lhs.isLocal }
                return lhs.hostName.localizedCaseInsensitiveCompare(rhs.hostName) == .orderedAscending
            }
        guard !others.isEmpty else { return "" }

        var blocks: [String] = []
        for snap in others {
            let statusText = snap.isOnline ? "在线" : "离线"
            let scopeTag = snap.isLocal ? "本机" : "远端"
            let header = "### \(snap.hostName)（\(scopeTag) · \(statusText) · \(snap.agents.count) 会话 / \(snap.workingCount) 运行中 / \(snap.attentionCount) 待确认）"
            if snap.agents.isEmpty {
                blocks.append(header + "\n  （当前无活跃 Agent）")
            } else {
                let rows = snap.agents.prefix(12).map { ag -> String in
                    let pane = ag.paneId ?? ag.sessionId
                    let ws = ag.workspace ?? ag.displayName
                    let kind = ag.agent ?? ag.source
                    let preview = String(ag.summary.prefix(72))
                    return "  - \(pane) | \(ws) | \(kind) | \(ag.status) | \(preview)"
                }
                blocks.append(header + "\n" + rows.joined(separator: "\n"))
            }
        }
        return "[TermBridge Other Connected Hosts]\n" + blocks.joined(separator: "\n")
    }

    // MARK: - Internal Evaluation

    private func evaluateTimeDrivenState(now: Date) {
        // 1. Confirm debounced completions, detect stalled working sessions, escalate unanswered attention.
        for hostKey in Array(baselinesByHost.keys) {
            guard var hostBaseline = baselinesByHost[hostKey] else { continue }
            var modified = false

            for sid in Array(hostBaseline.keys) {
                guard var entry = hostBaseline[sid] else { continue }

                // 1a. Confirm debounced completion (>= 1.5s stable in "done")
                if let pendingSince = entry.pendingCompletionSince,
                   now.timeIntervalSince(pendingSince) >= completionDebounceSeconds,
                   let rec = entry.pendingCompletionRecord {
                    entry.pendingCompletionSince = nil
                    entry.pendingCompletionRecord = nil
                    modified = true
                    upsertSessionEvent(
                        hostKey: hostKey,
                        hostName: entry.pendingCompletionHostName ?? entry.latestHostName,
                        profile: entry.pendingCompletionProfile ?? entry.latestProfile,
                        hostID: entry.pendingCompletionHostID ?? entry.latestHostID,
                        isLocal: entry.pendingCompletionIsLocal,
                        record: rec,
                        kind: .completed,
                        summary: cleanSummary(rec),
                        bannerTTL: completedBannerTTL,
                        retentionTTL: completedRetentionTTL,
                        now: now
                    )
                }

                // 1b. Escalate unanswered attention (> 2m)
                if let attSince = entry.attentionSince,
                   now.timeIntervalSince(attSince) >= attentionEscalationSeconds {
                    if let evIdx = events.firstIndex(where: {
                        $0.hostKey == hostKey && $0.sessionId == sid && $0.kind == .attention && !$0.isResolved
                    }), !events[evIdx].escalatedAttention {
                        events[evIdx].escalatedAttention = true
                        events[evIdx].isDismissedFromBanner = false
                    }
                }

                // 1c. Detect stalled working sessions (>= stalledThresholdMinutes without output/status change)
                if stalledThresholdMinutes > 0, Self.workingStatuses.contains(entry.status) {
                    let idleSec = now.timeIntervalSince(entry.lastActivityAt)
                    let thresholdSec = TimeInterval(stalledThresholdMinutes * 60)
                    if idleSec >= thresholdSec {
                        let mins = max(stalledThresholdMinutes, Int(idleSec / 60))
                        if !entry.stalledEmitted {
                            entry.stalledEmitted = true
                            modified = true
                            upsertSessionEvent(
                                hostKey: hostKey,
                                hostName: entry.latestHostName,
                                profile: entry.latestProfile,
                                hostID: entry.latestHostID,
                                isLocal: entry.latestIsLocal,
                                record: entry.latestRecord,
                                kind: .stalled,
                                summary: cleanSummary(entry.latestRecord),
                                bannerTTL: nil,
                                retentionTTL: nil,
                                stalledMinutes: mins,
                                now: now
                            )
                        } else if let evIdx = events.firstIndex(where: {
                            $0.hostKey == hostKey && $0.sessionId == sid && $0.kind == .stalled && !$0.isResolved
                        }), events[evIdx].stalledMinutes != mins {
                            events[evIdx].stalledMinutes = mins
                        }
                    }
                }

                hostBaseline[sid] = entry
            }

            if modified {
                baselinesByHost[hostKey] = hostBaseline
            }
        }

        // 2. Host offline grace timer (> 15s)
        for hostKey in Array(offlineByHost.keys) {
            guard var tracker = offlineByHost[hostKey], !tracker.emitted else { continue }
            if now.timeIntervalSince(tracker.since) >= hostOfflineGraceSeconds {
                tracker.emitted = true
                offlineByHost[hostKey] = tracker
                upsertHostEvent(
                    hostKey: hostKey,
                    hostName: tracker.hostName,
                    profileID: tracker.profileID,
                    hostID: tracker.hostID,
                    kind: .hostOffline,
                    summary: "设备「\(tracker.hostName)」连接中断已超过 \(Int(hostOfflineGraceSeconds)) 秒，正在后台重连。",
                    now: now
                )
            }
        }

        // 3. Prune expired retention events
        events.removeAll { ev in
            if let exp = ev.retentionExpiresAt, now >= exp {
                return true
            }
            return false
        }
    }

    private func upsertSessionEvent(
        hostKey: String,
        hostName: String,
        profile: ConnectionSettings?,
        hostID: String?,
        isLocal: Bool,
        record: AgentRecord,
        kind: FleetEventKind,
        summary: String,
        bannerTTL: TimeInterval?,
        retentionTTL: TimeInterval?,
        stalledMinutes: Int? = nil,
        now: Date
    ) {
        let route = MacNotificationRoute(agent: record, profile: profile)
        let bannerExp = bannerTTL.map { now.addingTimeInterval($0) }
        let retentionExp = retentionTTL.map { now.addingTimeInterval($0) }

        // Per-session coalescing: supersede any older unresolved/active event for this exact session.
        events.removeAll { $0.hostKey == hostKey && $0.sessionId == record.sessionId }

        let event = FleetEvent(
            id: UUID(),
            hostKey: hostKey,
            hostName: hostName,
            profileID: profile?.id,
            hostID: hostID,
            isLocal: isLocal,
            sessionId: record.sessionId,
            workspace: record.workspace ?? record.displayName,
            paneId: record.paneId,
            agentName: record.agent ?? record.displayName,
            kind: kind,
            summary: summary,
            occurredAt: now,
            bannerExpiresAt: bannerExp,
            retentionExpiresAt: retentionExp,
            isRead: false,
            isDismissedFromBanner: false,
            isResolved: false,
            escalatedAttention: false,
            stalledMinutes: stalledMinutes,
            route: route,
            agentRecord: record
        )
        events.insert(event, at: 0)
        trimEventsIfNeeded()
    }

    private func upsertHostEvent(
        hostKey: String,
        hostName: String,
        profileID: UUID?,
        hostID: String?,
        kind: FleetEventKind,
        summary: String,
        now: Date
    ) {
        events.removeAll { $0.hostKey == hostKey && $0.sessionId == nil && ($0.kind == .hostOffline || $0.kind == .hostOnline) }
        let event = FleetEvent(
            id: UUID(),
            hostKey: hostKey,
            hostName: hostName,
            profileID: profileID,
            hostID: hostID,
            isLocal: false,
            sessionId: nil,
            workspace: nil,
            paneId: nil,
            agentName: nil,
            kind: kind,
            summary: summary,
            occurredAt: now,
            bannerExpiresAt: now.addingTimeInterval(hostEventBannerTTL),
            retentionExpiresAt: now.addingTimeInterval(hostEventRetentionTTL),
            isRead: false,
            isDismissedFromBanner: false,
            isResolved: kind == .hostOnline,
            escalatedAttention: false,
            stalledMinutes: nil,
            route: nil,
            agentRecord: nil
        )
        events.insert(event, at: 0)
        trimEventsIfNeeded()
    }

    private func resolveSessionEvents(hostKey: String, sessionId: String, kinds: Set<FleetEventKind>) {
        for idx in events.indices where events[idx].hostKey == hostKey && events[idx].sessionId == sessionId && kinds.contains(events[idx].kind) {
            events[idx].isResolved = true
            events[idx].isDismissedFromBanner = true
        }
    }

    private func resolveHostEvents(hostKey: String, kind: FleetEventKind) {
        for idx in events.indices where events[idx].hostKey == hostKey && events[idx].sessionId == nil && events[idx].kind == kind {
            events[idx].isResolved = true
            events[idx].isDismissedFromBanner = true
        }
    }

    private func resolveAllStalledEvents() {
        for hostKey in Array(baselinesByHost.keys) {
            guard var hostBaseline = baselinesByHost[hostKey] else { continue }
            for sid in Array(hostBaseline.keys) {
                hostBaseline[sid]?.stalledEmitted = false
            }
            baselinesByHost[hostKey] = hostBaseline
        }
        for idx in events.indices where events[idx].kind == .stalled {
            events[idx].isResolved = true
            events[idx].isDismissedFromBanner = true
        }
    }

    private func trimEventsIfNeeded() {
        if events.count > maxRetainedEvents {
            events = Array(events.prefix(maxRetainedEvents))
        }
    }

    private func cleanSummary(_ record: AgentRecord) -> String {
        let raw = record.preview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty {
            return record.displayName
        }
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if singleLine.count <= 140 { return singleLine }
        return String(singleLine.prefix(139)) + "…"
    }

    private func recomputePublishedState(now: Date) {
        // Sort events: unresolved actionable first (by severity desc, then newest), then recent non-actionable by newest.
        let sortedEvents = events.sorted { lhs, rhs in
            if lhs.isActionable != rhs.isActionable { return lhs.isActionable }
            if lhs.isActionable && lhs.kind.severity != rhs.kind.severity {
                return lhs.kind.severity > rhs.kind.severity
            }
            return lhs.occurredAt > rhs.occurredAt
        }
        if sortedEvents != events {
            events = sortedEvents
        }

        let sortedSnaps = Array(snapshotsByHost.values).sorted { lhs, rhs in
            if lhs.isLocal != rhs.isLocal { return lhs.isLocal }
            return lhs.hostName.localizedCaseInsensitiveCompare(rhs.hostName) == .orderedAscending
        }
        if sortedSnaps != hostSnapshots {
            hostSnapshots = sortedSnaps
        }

        let activeBanners = events.filter { $0.isBannerActive(at: now) }
        let nextBanner = activeBanners.first
        if nextBanner != bannerEvent {
            bannerEvent = nextBanner
        }
        if activeBanners.count != activeBannerCount {
            activeBannerCount = activeBanners.count
        }

        let nextUnread = events.filter { !$0.isRead && !$0.isResolved }.count
        if nextUnread != unreadCount {
            unreadCount = nextUnread
        }

        let nextActionable = events.filter(\.isActionable).count
        if nextActionable != actionableCount {
            actionableCount = nextActionable
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
