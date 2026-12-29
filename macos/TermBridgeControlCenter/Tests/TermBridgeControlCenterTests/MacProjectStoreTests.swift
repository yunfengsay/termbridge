import XCTest
@testable import TermBridgeControlCenter

final class MacProjectStoreTests: XCTestCase {
    private func makeAgent(
        id: String,
        name: String? = nil,
        workspace: String? = nil,
        cwd: String? = nil,
        status: String = "idle",
        statusChangedAt: TimeInterval = 1_000
    ) -> AgentRecord {
        AgentRecord(
            sessionId: id,
            source: "herdr",
            name: name ?? id,
            workspace: workspace,
            paneId: id.replacingOccurrences(of: "herdr:", with: ""),
            agent: "agy",
            status: status,
            preview: nil,
            lastSeenAt: statusChangedAt,
            statusChangedAt: statusChangedAt,
            present: true,
            cwd: cwd
        )
    }

    func testThreeTierExclusiveAssignmentMatchesHostSemantics() {
        let projects = [
            ProjectRecord(
                id: "proj_root", name: "Code Root", icon: "folder", color: "slate", pinned: false,
                cwd: "~/code", workspace: nil, sessionIds: []
            ),
            ProjectRecord(
                id: "proj_canvas", name: "Canvas / Motif", icon: "sparkles", color: "indigo", pinned: true,
                cwd: "~/code/canvas-three-gpu", workspace: "Canvas 文档编辑器", sessionIds: ["herdr:w36:p3"]
            ),
            ProjectRecord(
                id: "proj_tb", name: "TermBridge", icon: "terminal", color: "blue", pinned: true,
                cwd: "~/code/termbridge-oss", workspace: "TermBridge 开发", sessionIds: ["herdr:w2S:p1"]
            ),
        ]

        let agents = [
            // Tier 1: explicit sessionId wins over workspace & cwd
            makeAgent(id: "herdr:w36:p3", name: "GhostTab", workspace: "TermBridge 开发", cwd: "/Users/yunfeng/code/termbridge-oss", status: "working"),
            // Tier 2: workspace match wins over cwd
            makeAgent(id: "herdr:w3J:p1", name: "Doc", workspace: "Canvas 文档编辑器", cwd: "/Users/yunfeng/code/other"),
            // Tier 3: longest cwd prefix wins over shorter ~/code
            makeAgent(id: "herdr:w9:p1", name: "Subdir", workspace: "Misc", cwd: "/Users/yunfeng/code/termbridge-oss/ios"),
            // Unassigned: no rule matches
            makeAgent(id: "herdr:w9:p2", name: "Random", workspace: "Other", cwd: "/Users/yunfeng/Desktop"),
        ]

        let result = ProjectRecord.assignAgents(projects: projects, agents: agents)
        XCTAssertEqual(Set(result.byProjectID["proj_canvas"]?.map(\.sessionId) ?? []), ["herdr:w36:p3", "herdr:w3J:p1"])
        XCTAssertEqual(result.byProjectID["proj_tb"]?.map(\.sessionId), ["herdr:w9:p1"])
        XCTAssertEqual(result.byProjectID["proj_root"]?.map(\.sessionId), [])
        XCTAssertEqual(result.unassigned.map(\.sessionId), ["herdr:w9:p2"])
        XCTAssertEqual(result.ownerBySessionID["herdr:w36:p3"], "proj_canvas")
    }

    func testLocalStoreUpsertMoveTogglePinAndDeleteRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-mac-projects-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("projects.json")
        let store = MacLocalProjectStore(fileURL: file, projectsRootURL: dir, homePath: "/Users/yunfeng")

        let a1 = makeAgent(id: "herdr:w1:p1", name: "One", workspace: "WS", cwd: "/Users/yunfeng/code/alpha", status: "working", statusChangedAt: 5_000)
        let p1 = try store.upsert(
            MacProjectDraft(name: "Alpha", icon: "sparkles", color: "indigo", pinned: true, cwd: "/Users/yunfeng/code/alpha", sessionIds: ["herdr:w1:p1"]),
            agents: [a1],
            nowMs: 2_000
        )
        XCTAssertEqual(p1.cwd, "~/code/alpha")
        XCTAssertEqual(p1.activeSessionCount, 1)

        // Duplicate name rejected
        XCTAssertThrowsError(try store.upsert(MacProjectDraft(name: "alpha"))) { err in
            XCTAssertEqual(err as? MacLocalProjectStore.StoreError, .duplicateName("Alpha"))
        }

        let p2 = try store.upsert(MacProjectDraft(name: "Beta", icon: "terminal", color: "blue", pinned: false), agents: [a1], nowMs: 3_000)

        // Moving herdr:w1:p1 from Alpha to Beta detaches it from Alpha's explicit sessionIds
        let afterMove = try store.moveSession("herdr:w1:p1", toProjectID: p2.id, agents: [a1], nowMs: 4_000)
        let alphaAfter = afterMove.first { $0.id == p1.id }
        let betaAfter = afterMove.first { $0.id == p2.id }
        XCTAssertEqual(alphaAfter?.sessionIds, [])
        XCTAssertEqual(betaAfter?.sessionIds, ["herdr:w1:p1"])

        // Toggle pin & delete
        let afterUnpin = try store.togglePinned(id: p1.id, agents: [a1], nowMs: 5_000)
        XCTAssertEqual(afterUnpin.first { $0.id == p1.id }?.pinned, false)

        let afterDelete = try store.delete(id: p1.id, agents: [a1])
        XCTAssertEqual(afterDelete.map(\.id), [p2.id])
    }

    func testSessionDirectoryGroupsByProjectsWhenConfiguredAndFallsBackToWorkspaceWhenEmpty() {
        let a1 = makeAgent(id: "herdr:w1:p1", name: "GhostTab", workspace: "TermBridge", cwd: "/Users/yunfeng/code/canvas", status: "working")
        let a2 = makeAgent(id: "herdr:w1:p2", name: "MacApp", workspace: "TermBridge", cwd: "/Users/yunfeng/code/tb", status: "idle")
        let a3 = makeAgent(id: "herdr:w2:p1", name: "Other", workspace: "Misc", cwd: "/Users/yunfeng/Desktop", status: "idle")

        // Without projects -> existing Herdr workspace grouping
        let fallback = SessionDirectory.groups([a1, a2, a3], projects: [])
        XCTAssertEqual(fallback.map(\.title), ["Misc", "TermBridge"])
        XCTAssertNil(fallback.first?.project)

        // With projects -> grouped strictly by ProjectRecord + Unassigned
        let projects = [
            ProjectRecord(id: "proj_c", name: "Canvas", icon: "sparkles", color: "indigo", pinned: true, sessionIds: ["herdr:w1:p1"]),
            ProjectRecord(id: "proj_t", name: "TermBridge", icon: "terminal", color: "blue", pinned: false, cwd: "~/code/tb"),
        ]
        let grouped = SessionDirectory.groups([a1, a2, a3], projects: projects)
        XCTAssertEqual(grouped.map(\.title), ["Canvas", "TermBridge", SessionDirectory.unassignedProjectGroupTitle])
        XCTAssertEqual(grouped[0].rows.map(\.id), ["herdr:w1:p1"])
        XCTAssertEqual(grouped[0].project?.id, "proj_c")
        XCTAssertEqual(grouped[1].rows.map(\.id), ["herdr:w1:p2"])
        XCTAssertEqual(grouped[2].rows.map(\.id), ["herdr:w2:p1"])
        XCTAssertNil(grouped[2].project)
    }
}
