import Foundation

/// How sessions open on this Mac: each in a window of its own, or all in one
/// navigator window listed by workspace the way Herdr shows them.
enum SessionWindowMode: String, CaseIterable, Identifiable {
    case standalone, navigator
    static let defaultsKey = "session.windowMode"
    var id: String { rawValue }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: defaultsKey) ?? "") ?? .standalone
    }

    var title: String {
        switch self {
        case .standalone: return "独立窗口"
        case .navigator: return "按目录导航"
        }
    }

    /// One line under the option in settings. Both are always shown, so
    /// switching never changes the height of the page.
    var summary: String {
        switch self {
        case .standalone: return "每个会话一个窗口"
        case .navigator: return "一个窗口按工作区切换"
        }
    }

    /// The rest, for the tooltip.
    var detail: String {
        switch self {
        case .standalone:
            return "每个会话单独一个窗口。关闭窗口只断开连接，Agent 继续运行。"
        case .navigator:
            return "与 Herdr 相同：所有会话在一个窗口里，左侧按工作区（项目目录）列出 Agent 和状态，点选即切换。"
                + "最近查看的 \(SessionNavigatorController.liveLimit) 个会话保持连接，切回即时；更早的只断开查看，Agent 继续运行。"
        }
    }
}

/// The navigator's list: every Agent under the Herdr workspace it runs in,
/// which is normally one project directory. Sessions without a workspace (TB
/// PTYs) share a final group.
///
/// Groups and rows keep their places when an Agent changes status, so the list
/// never moves under the pointer; the status is shown on the row instead.
enum SessionDirectory {
    struct Group: Identifiable, Equatable {
        /// The project ID, workspace label, or "" for unassigned / no-workspace sessions.
        let id: String
        let title: String
        let rows: [Row]
        let project: ProjectRecord?
        let isUnassignedProjectGroup: Bool
        var attention: Int { rows.filter { $0.agent.needsAttention }.count }
        var working: Int { rows.filter { $0.agent.isWorking }.count }

        init(
            id: String,
            title: String,
            rows: [Row],
            project: ProjectRecord? = nil,
            isUnassignedProjectGroup: Bool = false
        ) {
            self.id = id
            self.title = title
            self.rows = rows
            self.project = project
            self.isUnassignedProjectGroup = isUnassignedProjectGroup
        }
    }

    struct Row: Identifiable, Equatable {
        let agent: AgentRecord
        let title: String
        var id: String { agent.sessionId }
        /// Blocked-state title takeover: show the concrete OSC 7501 prompt as the primary line.
        var primaryTitle: String { agent.blockedActionTitle ?? title }
        /// The status, then the Agent's latest summary on the same line.
        var detail: String {
            let status = SessionDirectory.statusLabel(for: agent)
            let context = clean(agent.preview?.replacingOccurrences(of: "\n", with: " "))
                ?? clean(agent.statusTitle)
                ?? agent.compactPath
            guard let context else { return status }
            return status + " · " + String(context.prefix(160))
        }
        var secondaryLine: String {
            if agent.blockedActionTitle != nil {
                return title + " · " + detail
            }
            return detail
        }
    }

    static let otherGroupTitle = "其他会话"
    static let unassignedProjectGroupTitle = "未分组"

    /// Groups sessions by configured Projects (exclusive 3-tier `sessionIds > workspace > cwd`)
    /// when non-archived projects exist, falling back to Herdr workspace grouping otherwise.
    static func groups(
        _ agents: [AgentRecord],
        projects: [ProjectRecord] = [],
        includeEmptyProjects: Bool = false
    ) -> [Group] {
        let activeProjects = projects.filter { !$0.archived }
        if !activeProjects.isEmpty {
            let assignment = ProjectRecord.assignAgents(projects: activeProjects, agents: agents)
            let orderedProjects = ProjectRecord.sortedForDisplay(activeProjects, assigned: assignment.byProjectID)
            var result: [Group] = []
            for project in orderedProjects {
                let members = (assignment.byProjectID[project.id] ?? [])
                    .sorted { $0.sessionId.localizedStandardCompare($1.sessionId) == .orderedAscending }
                if members.isEmpty && !includeEmptyProjects { continue }
                let rows = makeRows(members, groupLabel: project.name)
                result.append(Group(id: "project:\(project.id)", title: project.name, rows: rows, project: project))
            }
            if !assignment.unassigned.isEmpty {
                let orderedUnassigned = assignment.unassigned
                    .sorted { $0.sessionId.localizedStandardCompare($1.sessionId) == .orderedAscending }
                result.append(Group(
                    id: "project:__unassigned__",
                    title: unassignedProjectGroupTitle,
                    rows: makeRows(orderedUnassigned, groupLabel: nil),
                    project: nil,
                    isUnassignedProjectGroup: true
                ))
            }
            return result
        }

        return Dictionary(grouping: agents) { clean($0.workspace) ?? "" }
            .map { workspace, members -> Group in
                let ordered = members.sorted { $0.sessionId.localizedStandardCompare($1.sessionId) == .orderedAscending }
                let rows = makeRows(ordered, groupLabel: workspace.isEmpty ? nil : workspace)
                return Group(id: workspace, title: workspace.isEmpty ? otherGroupTitle : workspace, rows: rows)
            }
            .sorted { left, right in
                if left.id.isEmpty != right.id.isEmpty { return right.id.isEmpty }
                switch left.title.localizedStandardCompare(right.title) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: return left.id < right.id
                }
            }
    }

    private static func makeRows(_ ordered: [AgentRecord], groupLabel: String?) -> [Row] {
        let titles = ordered.map { baseTitle($0, workspace: groupLabel) }
        return zip(ordered, titles).map { agent, title in
            // Two Claudes in one directory are told apart by their pane.
            Row(agent: agent, title: titles.filter { $0 == title }.count > 1 ? "\(title) · \(shortID(agent))" : title)
        }
    }

    /// The row's name for one session, outside any list.
    static func title(_ agent: AgentRecord) -> String {
        baseTitle(agent, workspace: clean(agent.workspace))
    }

    static func baseTitle(_ agent: AgentRecord, workspace: String?) -> String {
        let name = clean(agent.name)
        // Herdr falls back to the workspace label when an Agent has no name of
        // its own; repeating the group's title on every row would say nothing.
        if let name, name != workspace { return name }
        if let kind = clean(agent.agent) {
            return kind == kind.lowercased() ? kind.prefix(1).uppercased() + kind.dropFirst() : kind
        }
        return workspace == nil ? name ?? agent.sessionId : "终端"
    }

    /// Herdr's pane within its workspace (`p2`), or the start of a TB session ID.
    static func shortID(_ agent: AgentRecord) -> String {
        if agent.source == "rex" || agent.sessionId.hasPrefix("rex:") {
            let raw = clean(agent.paneId) ?? String(agent.sessionId.dropFirst("rex:".count))
            let body = raw.hasPrefix("block:") ? String(raw.dropFirst("block:".count)) : raw
            return "rex:" + String(body.prefix(6))
        }
        let herdr = agent.sessionId.hasPrefix("herdr:") ? String(agent.sessionId.dropFirst("herdr:".count)) : nil
        if let pane = clean(agent.paneId) ?? herdr {
            return pane.split(separator: ":").last.map(String.init) ?? pane
        }
        return String(agent.sessionId.prefix(8))
    }

    static func statusLabel(for agent: AgentRecord) -> String {
        if agent.needsAttention {
            switch agent.statusKind?.lowercased() {
            case "permission": return "等待审批"
            case "question": return "等待回复"
            case "auth": return "等待认证"
            default: break
            }
        }
        return statusLabel(agent.status)
    }

    static func statusLabel(_ status: String) -> String {
        switch status.lowercased() {
        case "working", "running", "active": return "工作中"
        case "waiting", "blocked": return "等待处理"
        case "approval", "waiting_approval": return "等待批准"
        case "failed", "error": return "出错"
        case "done": return "已完成"
        case "idle": return "空闲"
        case "ready": return "就绪"
        case "unknown", "": return "状态未知"
        default: return status
        }
    }
}

private func clean(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
}
