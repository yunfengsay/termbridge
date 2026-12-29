import Foundation
import SwiftUI

/// Desaturated, grayscale-tested project icon accents matching iOS `ProjectAccentPalette`.
enum MacProjectAccentPalette {
    static func color(for key: String, scheme: ColorScheme) -> Color {
        let dark = scheme == .dark
        switch key.lowercased() {
        case "rose", "pink", "red":
            return dark
                ? Color(red: 0.90, green: 0.56, blue: 0.65)
                : Color(red: 0.78, green: 0.43, blue: 0.52)
        case "purple", "violet":
            return dark
                ? Color(red: 0.66, green: 0.56, blue: 0.90)
                : Color(red: 0.48, green: 0.38, blue: 0.72)
        case "indigo":
            return dark
                ? Color(red: 0.54, green: 0.58, blue: 0.90)
                : Color(red: 0.36, green: 0.40, blue: 0.73)
        case "teal", "cyan", "mint":
            return dark
                ? Color(red: 0.37, green: 0.74, blue: 0.79)
                : Color(red: 0.19, green: 0.56, blue: 0.62)
        case "green":
            return dark
                ? Color(red: 0.41, green: 0.73, blue: 0.54)
                : Color(red: 0.24, green: 0.55, blue: 0.37)
        case "amber", "orange", "yellow":
            return dark
                ? Color(red: 0.91, green: 0.65, blue: 0.33)
                : Color(red: 0.77, green: 0.49, blue: 0.17)
        case "slate", "gray", "grey":
            return dark
                ? Color(red: 0.61, green: 0.66, blue: 0.72)
                : Color(red: 0.40, green: 0.45, blue: 0.51)
        default: // blue
            return dark
                ? Color(red: 0.42, green: 0.65, blue: 0.96)
                : Color(red: 0.23, green: 0.48, blue: 0.84)
        }
    }
}

/// Editable draft passed between the macOS popover editor and `ControlCenterModel`.
struct MacProjectDraft: Equatable, Sendable {
    var id: String?
    var name: String
    var icon: String
    var color: String
    var pinned: Bool
    var cwd: String
    var workspace: String
    var sessionIds: [String]
    var notes: String
    var archived: Bool

    init(
        id: String? = nil,
        name: String = "",
        icon: String = "folder",
        color: String = "blue",
        pinned: Bool = false,
        cwd: String = "",
        workspace: String = "",
        sessionIds: [String] = [],
        notes: String = "",
        archived: Bool = false
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.color = color
        self.pinned = pinned
        self.cwd = cwd
        self.workspace = workspace
        self.sessionIds = sessionIds
        self.notes = notes
        self.archived = archived
    }

    init(project: ProjectRecord) {
        self.id = project.id
        self.name = project.name
        self.icon = project.icon
        self.color = project.color
        self.pinned = project.pinned
        self.cwd = project.cwd ?? ""
        self.workspace = project.workspace ?? ""
        self.sessionIds = project.sessionIds
        self.notes = project.notes ?? ""
        self.archived = project.archived
    }
}

struct MacProjectAssignmentResult: Equatable, Sendable {
    let byProjectID: [String: [AgentRecord]]
    let unassigned: [AgentRecord]
    let ownerBySessionID: [String: String]
}

extension ProjectRecord {
    /// Exclusively assigns each live `AgentRecord` to at most one non-archived project
    /// matching Host `ProjectStore.assignSessions` & iOS `ProjectRecord.assignSessions`:
    ///   1. Explicit `sessionIds` membership (highest priority)
    ///   2. Exact `workspace` name match (case-insensitive)
    ///   3. Longest / most-specific normalized `cwd` directory prefix match
    static func assignAgents(
        projects: [ProjectRecord],
        agents: [AgentRecord]
    ) -> MacProjectAssignmentResult {
        let activeProjects = projects.filter { !$0.archived }
        var explicitOwner: [String: String] = [:]
        var workspaceOwner: [String: String] = [:]
        var cwdOwners: [(id: String, normCwd: String)] = []

        for project in activeProjects {
            for sid in project.sessionIds where explicitOwner[sid] == nil {
                explicitOwner[sid] = project.id
            }
            if let ws = project.workspace?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !ws.isEmpty, workspaceOwner[ws] == nil {
                workspaceOwner[ws] = project.id
            }
            if let normCwd = normalizePath(project.cwd) {
                cwdOwners.append((project.id, normCwd))
            }
        }
        cwdOwners.sort { $0.normCwd.count > $1.normCwd.count }

        var byProjectID: [String: [AgentRecord]] = [:]
        for project in projects { byProjectID[project.id] = [] }
        var unassigned: [AgentRecord] = []
        var ownerBySessionID: [String: String] = [:]

        for agent in agents {
            var ownerID = explicitOwner[agent.sessionId]
            if ownerID == nil,
               let agentWs = agent.workspace?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !agentWs.isEmpty {
                ownerID = workspaceOwner[agentWs]
            }
            if ownerID == nil, let candidate = normalizePath(agent.cwd) {
                ownerID = cwdOwners.first {
                    candidate == $0.normCwd || candidate.hasPrefix($0.normCwd + "/")
                }?.id
            }
            if let ownerID {
                byProjectID[ownerID, default: []].append(agent)
                ownerBySessionID[agent.sessionId] = ownerID
            } else {
                unassigned.append(agent)
            }
        }

        return MacProjectAssignmentResult(
            byProjectID: byProjectID,
            unassigned: unassigned,
            ownerBySessionID: ownerBySessionID
        )
    }

    /// Sort non-archived projects in the same canonical order as Host `ProjectStore.list`:
    /// pinned first, then latest activity/update timestamp descending, then name ascending.
    static func sortedForDisplay(
        _ projects: [ProjectRecord],
        assigned: [String: [AgentRecord]]
    ) -> [ProjectRecord] {
        projects
            .filter { !$0.archived }
            .sorted { lhs, rhs in
                if lhs.pinned != rhs.pinned { return lhs.pinned }
                let lhsActivity = max(
                    lhs.lastActivityAtMs ?? lhs.updatedAtMs,
                    (assigned[lhs.id] ?? []).map(\.statusChangedAt).max() ?? 0
                )
                let rhsActivity = max(
                    rhs.lastActivityAtMs ?? rhs.updatedAtMs,
                    (assigned[rhs.id] ?? []).map(\.statusChangedAt).max() ?? 0
                )
                if lhsActivity != rhsActivity { return lhsActivity > rhsActivity }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }
}

/// Thread-safe local persistence for `~/.termbridge/projects.json`, schema-compatible with
/// Host `packages/host/src/projects.ts` (`{ version: 1, projects: [...] }`).
final class MacLocalProjectStore: @unchecked Sendable {
    enum StoreError: LocalizedError, Equatable {
        case emptyName
        case duplicateName(String)
        case notFound
        case limitReached

        var errorDescription: String? {
            switch self {
            case .emptyName: return "分组名称不能为空。"
            case .duplicateName(let existing): return "已存在名为「\(existing)」的分组。"
            case .notFound: return "未找到目标分组。"
            case .limitReached: return "分组数量已达上限（200）。"
            }
        }
    }

    private struct StoredEnvelope: Codable {
        let version: Int
        let projects: [StoredProject]
    }

    private struct StoredProject: Codable {
        let id: String
        var name: String
        var icon: String
        var color: String
        var pinned: Bool
        var cwd: String?
        var workspace: String?
        var sessionIds: [String]?
        var notes: String?
        var archived: Bool?
        let createdAt: Double
        var updatedAt: Double
    }

    private static let maxProjects = 200
    let fileURL: URL
    let projectsRootURL: URL
    private let homePath: String
    private let lock = NSLock()
    private var cachedModifiedAt: Date?
    private var cachedSize: Int?
    private var cachedInode: UInt64?
    private var cachedProjects: [ProjectRecord] = []

    init(
        fileURL: URL = ProcessInfo.processInfo.environment["TB_PROJECTS_FILE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".termbridge/projects.json"),
        projectsRootURL: URL = ProcessInfo.processInfo.environment["TB_BRAIN_FILES_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("code"),
        homePath: String = NSHomeDirectory()
    ) {
        self.fileURL = fileURL
        self.projectsRootURL = projectsRootURL
        self.homePath = homePath
    }

    /// Reads stored projects from disk using `(mtime, size, inode)` caching. Returns `[]` when absent.
    func loadIfChanged(agents: [AgentRecord] = []) -> [ProjectRecord] {
        let stored = readStoredCached()
        return enrich(stored, agents: agents)
    }

    func upsert(_ draft: MacProjectDraft, agents: [AgentRecord] = [], nowMs: Double = Date().timeIntervalSince1970 * 1_000) throws -> ProjectRecord {
        let cleanedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedName.isEmpty else { throw StoreError.emptyName }
        let boundedName = String(cleanedName.prefix(120))

        var list = readStoredRaw()
        let existingIndex = draft.id.flatMap { id in list.firstIndex { $0.id == id } }
        let existing = existingIndex.map { list[$0] }

        if let duplicate = list.first(where: {
            $0.id != existing?.id && $0.name.localizedCaseInsensitiveCompare(boundedName) == .orderedSame
        }) {
            throw StoreError.duplicateName(duplicate.name)
        }
        if existing == nil && list.count >= Self.maxProjects {
            throw StoreError.limitReached
        }

        let icon = normalizeIcon(draft.icon)
        let color = normalizeColor(draft.color)
        let cwd = normalizeDisplayCwd(draft.cwd)
        let workspace = cleanOptional(draft.workspace, limit: 160)
        let notes = cleanMultilineOptional(draft.notes, limit: 4_000)
        let sessionIds = dedupedSessionIds(draft.sessionIds)
        let targetID = existing?.id ?? "proj_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased())"

        // Enforce exclusive explicit membership across projects: any session explicitly added
        // to this project is detached from sibling projects' explicit `sessionIds`.
        if !sessionIds.isEmpty {
            let claimed = Set(sessionIds)
            for idx in list.indices where list[idx].id != targetID {
                if let siblingIds = list[idx].sessionIds {
                    let filtered = siblingIds.filter { !claimed.contains($0) }
                    if filtered.count != siblingIds.count {
                        list[idx].sessionIds = filtered.isEmpty ? nil : filtered
                        list[idx].updatedAt = nowMs
                    }
                }
            }
        }

        let record = StoredProject(
            id: targetID,
            name: boundedName,
            icon: icon,
            color: color,
            pinned: draft.pinned,
            cwd: cwd,
            workspace: workspace,
            sessionIds: sessionIds.isEmpty ? nil : sessionIds,
            notes: notes,
            archived: draft.archived ? true : nil,
            createdAt: existing?.createdAt ?? nowMs,
            updatedAt: nowMs
        )

        if let existingIndex {
            list[existingIndex] = record
        } else {
            list.append(record)
        }

        try writeAtomic(list)
        let enriched = enrich(list, agents: agents)
        return enriched.first { $0.id == targetID } ?? toProjectRecord(record)
    }

    /// Moves a single session into `targetProjectID` (or removes explicit ownership when `targetProjectID == nil`).
    func moveSession(_ sessionID: String, toProjectID targetProjectID: String?, agents: [AgentRecord] = [], nowMs: Double = Date().timeIntervalSince1970 * 1_000) throws -> [ProjectRecord] {
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return loadIfChanged(agents: agents) }
        var list = readStoredRaw()
        var mutated = false
        for idx in list.indices {
            var ids = list[idx].sessionIds ?? []
            if list[idx].id == targetProjectID {
                if !ids.contains(trimmed) {
                    ids.append(trimmed)
                    list[idx].sessionIds = ids
                    list[idx].updatedAt = nowMs
                    mutated = true
                }
            } else if ids.contains(trimmed) {
                ids.removeAll { $0 == trimmed }
                list[idx].sessionIds = ids.isEmpty ? nil : ids
                list[idx].updatedAt = nowMs
                mutated = true
            }
        }
        if mutated {
            try writeAtomic(list)
        }
        return enrich(list, agents: agents)
    }

    func togglePinned(id: String, agents: [AgentRecord] = [], nowMs: Double = Date().timeIntervalSince1970 * 1_000) throws -> [ProjectRecord] {
        var list = readStoredRaw()
        guard let idx = list.firstIndex(where: { $0.id == id }) else { throw StoreError.notFound }
        list[idx].pinned.toggle()
        list[idx].updatedAt = nowMs
        try writeAtomic(list)
        return enrich(list, agents: agents)
    }

    func delete(id: String, agents: [AgentRecord] = []) throws -> [ProjectRecord] {
        var list = readStoredRaw()
        guard let idx = list.firstIndex(where: { $0.id == id }) else { throw StoreError.notFound }
        list.remove(at: idx)
        try writeAtomic(list)
        return enrich(list, agents: agents)
    }

    func discoverDirectories() -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: projectsRootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let items: [(display: String, mtime: Date)] = entries.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]),
                  values.isDirectory == true,
                  url.lastPathComponent != "node_modules" else { return nil }
            let display = normalizeDisplayCwd(url.path) ?? url.path
            return (display, values.contentModificationDate ?? .distantPast)
        }
        return items
            .sorted { $0.mtime > $1.mtime || ($0.mtime == $1.mtime && $0.display < $1.display) }
            .prefix(40)
            .map(\.display)
    }

    static func discoverWorkspaces(from agents: [AgentRecord]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for agent in agents {
            guard let ws = agent.workspace?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty else { continue }
            let key = ws.lowercased()
            if seen.insert(key).inserted {
                result.append(ws)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    // MARK: - Private

    private func readStoredCached() -> [StoredProject] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            lock.withLock {
                cachedModifiedAt = nil; cachedSize = nil; cachedInode = nil; cachedProjects = []
            }
            return []
        }
        let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
        let modAt = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.intValue
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
        if let hit = lock.withLock({ () -> [ProjectRecord]? in
            guard cachedModifiedAt == modAt, cachedSize == size, cachedInode == inode else { return nil }
            return cachedProjects
        }) {
            return hit.map {
                StoredProject(
                    id: $0.id, name: $0.name, icon: $0.icon, color: $0.color, pinned: $0.pinned,
                    cwd: $0.cwd, workspace: $0.workspace,
                    sessionIds: $0.sessionIds.isEmpty ? nil : $0.sessionIds,
                    notes: $0.notes, archived: $0.archived ? true : nil,
                    createdAt: $0.createdAtMs, updatedAt: $0.updatedAtMs
                )
            }
        }
        let raw = readStoredRaw()
        let baseRecords = raw.map(toProjectRecord)
        lock.withLock {
            cachedModifiedAt = modAt
            cachedSize = size
            cachedInode = inode
            cachedProjects = baseRecords
        }
        return raw
    }

    private func readStoredRaw() -> [StoredProject] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(StoredEnvelope.self, from: data) {
            return Array(envelope.projects.prefix(Self.maxProjects))
        }
        if let bare = try? decoder.decode([StoredProject].self, from: data) {
            return Array(bare.prefix(Self.maxProjects))
        }
        return []
    }

    private func writeAtomic(_ list: [StoredProject]) throws {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = try encoder.encode(StoredEnvelope(version: 1, projects: list))
        let tmp = dir.appendingPathComponent("\(fileURL.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).tmp")
        try payload.write(to: tmp, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try fm.replaceItemAt(fileURL, withItemAt: tmp)
        // Invalidate cache so next read sees exact on-disk attributes.
        lock.withLock {
            cachedModifiedAt = nil; cachedSize = nil; cachedInode = nil
        }
    }

    private func enrich(_ stored: [StoredProject], agents: [AgentRecord]) -> [ProjectRecord] {
        let base = stored.map(toProjectRecord)
        let assignment = ProjectRecord.assignAgents(projects: base, agents: agents)
        let enriched = base.map { record -> ProjectRecord in
            var copy = record
            let members = assignment.byProjectID[record.id] ?? []
            copy.activeSessionCount = members.filter(\.isWorking).count
            copy.attentionSessionCount = members.filter(\.needsAttention).count
            var latest = record.updatedAtMs
            for member in members {
                if member.statusChangedAt > latest { latest = member.statusChangedAt }
                if member.lastSeenAt > latest && (member.isWorking || member.needsAttention) {
                    latest = member.lastSeenAt
                }
            }
            copy.lastActivityAtMs = latest
            return copy
        }
        return ProjectRecord.sortedForDisplay(enriched, assigned: assignment.byProjectID)
    }

    private func toProjectRecord(_ item: StoredProject) -> ProjectRecord {
        ProjectRecord(
            id: item.id,
            name: item.name,
            icon: normalizeIcon(item.icon),
            color: normalizeColor(item.color),
            pinned: item.pinned,
            cwd: cleanOptional(item.cwd, limit: 1_024),
            workspace: cleanOptional(item.workspace, limit: 160),
            sessionIds: dedupedSessionIds(item.sessionIds ?? []),
            notes: cleanMultilineOptional(item.notes, limit: 4_000),
            archived: item.archived ?? false,
            createdAtMs: item.createdAt,
            updatedAtMs: item.updatedAt,
            lastActivityAtMs: item.updatedAt,
            activeSessionCount: 0,
            attentionSessionCount: 0
        )
    }

    private func normalizeIcon(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ProjectRecord.curatedIcons.contains(key) ? key : "folder"
    }

    private func normalizeColor(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ProjectRecord.curatedColors.contains(key) ? key : "blue"
    }

    private func normalizeDisplayCwd(_ raw: String) -> String? {
        guard var trimmed = cleanOptional(raw, limit: 1_024) else { return nil }
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        if !homePath.isEmpty {
            if trimmed == homePath { return "~" }
            if trimmed.hasPrefix(homePath + "/") {
                return "~" + trimmed.dropFirst(homePath.count)
            }
        }
        return trimmed
    }

    private func cleanOptional(_ raw: String?, limit: Int) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }

    private func cleanMultilineOptional(_ raw: String?, limit: Int) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }

    private func dedupedSessionIds(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in raw {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return Array(result.prefix(Self.maxProjects))
    }
}
