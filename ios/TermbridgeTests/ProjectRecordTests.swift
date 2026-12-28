import Foundation
import Testing
@testable import Termbridge

@Suite("ProjectRecord & Project Navigation")
struct ProjectRecordTests {
  @Test("Decodes projects_list_result control payload cleanly")
  func decodesProjectsList() throws {
    let message = ControlMessage(fields: [
      "t": .string("projects_list_result"),
      "projects": .array([
        .map([
          "id": .string("proj_abc123"),
          "name": .string("元画布"),
          "icon": .string("sparkles"),
          "color": .string("indigo"),
          "pinned": .bool(true),
          "cwd": .string("~/code/canvas-three-gpu"),
          "workspace": .string("canvas"),
          "notes": .string("核心渲染与桌面交互"),
          "createdAt": .int(1_700_000_000_000),
          "updatedAt": .int(1_700_000_060_000),
          "lastActivityAt": .int(1_700_000_120_000),
          "activeSessionCount": .int(2),
          "attentionSessionCount": .int(1),
        ]),
      ]),
    ])

    let projects = message.projects()
    #expect(projects.count == 1)
    let first = try #require(projects.first)
    #expect(first.id == "proj_abc123")
    #expect(first.name == "元画布")
    #expect(first.icon == "sparkles")
    #expect(first.color == "indigo")
    #expect(first.pinned == true)
    #expect(first.cwd == "~/code/canvas-three-gpu")
    #expect(first.workspace == "canvas")
    #expect(first.activeSessionCount == 2)
    #expect(first.attentionSessionCount == 1)
    #expect(ProjectRecord.sfSymbolName(for: first.icon) == "sparkles")
  }

  @Test("Matches live sessions across tilde and absolute home paths plus workspace names")
  func matchesSessionsByCwdPrefixAndWorkspace() {
    let project = ProjectRecord(
      id: "proj_1",
      name: "Canvas",
      cwd: "~/code/canvas-three-gpu",
      workspace: "motif"
    )
    let matchingSubdir = SessionInfo(
      sessionID: "herdr:w1:p1",
      command: "codex",
      cols: 120,
      rows: 36,
      createdAtMilliseconds: 1000,
      viewers: 1,
      source: "herdr",
      name: "Codex",
      status: "working",
      cwd: "/Users/developer/code/canvas-three-gpu/apps/macos-host"
    )
    let matchingWorkspace = SessionInfo(
      sessionID: "herdr:w2:p2",
      command: "claude",
      cols: 120,
      rows: 36,
      createdAtMilliseconds: 2000,
      viewers: 0,
      source: "herdr",
      name: "Claude",
      workspace: "Motif",
      status: "waiting_approval"
    )
    let unrelated = SessionInfo(
      sessionID: "herdr:w3:p3",
      command: "zsh",
      cols: 80,
      rows: 24,
      createdAtMilliseconds: 3000,
      viewers: 0,
      source: "herdr",
      name: "Other",
      cwd: "/Users/developer/code/canvas-three-gpu-extra"
    )

    let matched = project.matchingSessions(from: [unrelated, matchingSubdir, matchingWorkspace])
    // Attention session is prioritized before working session; unrelated prefix-collision is excluded.
    #expect(matched.map(\.sessionID) == ["herdr:w2:p2", "herdr:w1:p1"])
  }

  @Test("Formats compact Chinese relative timestamps matching the Projects UI")
  func formatsCompactRelativeTimestamps() {
    let now = Date(timeIntervalSince1970: 1_765_000_000) // Dec 2025
    let nowMs = now.timeIntervalSince1970 * 1_000

    #expect(ProjectRecord.formatRelativeTime(ms: nowMs - 30_000, now: now) == "刚刚")
    #expect(ProjectRecord.formatRelativeTime(ms: nowMs - 31 * 60 * 1_000, now: now) == "31 分钟")
    #expect(ProjectRecord.formatRelativeTime(ms: nowMs - 4 * 3600 * 1_000, now: now) == "4 小时前")
    let threeDaysAgo = ProjectRecord.formatRelativeTime(ms: nowMs - 3 * 86400 * 1_000, now: now)
    #expect(threeDaysAgo.contains("月") && threeDaysAgo.contains("日"))
  }

  @Test("TerminalRoute carries optional cwd and AppDetailRoute supports ProjectRoute")
  func navigationRoutesSupportProjectsAndCwd() {
    let profileID = UUID()
    let createWithCwd = TerminalRoute.create(
      agent: "codex",
      cwd: "~/code/termbridge-oss",
      displayName: "codex · TermBridge",
      profileID: profileID
    )
    #expect(createWithCwd.cwd == "~/code/termbridge-oss")
    #expect(createWithCwd.id.contains("~/code/termbridge-oss"))

    let projRoute = AppDetailRoute.project(ProjectRoute(projectID: "proj_1", profileID: profileID))
    #expect(projRoute.profileID == profileID)
    let stack = AppDetailStackRouter.push(projRoute, onto: [])
    #expect(stack == [projRoute])
  }

  @Test("Exclusively assigns sessions by explicit sessionIds > workspace > longest cwd")
  func exclusiveThreeTierSessionAssignment() {
    let canvas3d = ProjectRecord(
      id: "proj_3d",
      name: "Canvas 3D",
      cwd: "~/code/canvas-three-gpu",
      workspace: "Canvas 3D"
    )
    let motif = ProjectRecord(
      id: "proj_motif",
      name: "Motif",
      workspace: "Motif"
    )
    let cine = ProjectRecord(
      id: "proj_cine",
      name: "CineForge",
      cwd: "~/code/CineForge",
      sessionIds: ["herdr:w36:p5"]
    )
    let betterMe = ProjectRecord(
      id: "proj_better",
      name: "Better Me",
      sessionIds: ["herdr:w36:p7"]
    )
    let allProjects = [canvas3d, motif, cine, betterMe]

    let motifDoc = SessionInfo(
      sessionID: "herdr:w38:p1", command: "agy", cols: 120, rows: 36,
      createdAtMilliseconds: 1000, viewers: 0, source: "herdr",
      name: "Doc Editor", workspace: "Motif", status: "working",
      cwd: "/Users/developer/code/canvas-three-gpu"
    )
    let betterSessionInCineCwd = SessionInfo(
      sessionID: "herdr:w36:p7", command: "agy", cols: 120, rows: 36,
      createdAtMilliseconds: 2000, viewers: 0, source: "herdr",
      name: "Better Me", workspace: "TermBridge", status: "idle",
      cwd: "/Users/developer/code/CineForge"
    )
    let cineSessionInHome = SessionInfo(
      sessionID: "herdr:w36:p5", command: "agy", cols: 120, rows: 36,
      createdAtMilliseconds: 3000, viewers: 0, source: "herdr",
      name: "CineForge", workspace: "TermBridge", status: "idle",
      cwd: "/Users/developer"
    )

    let grouped = ProjectRecord.assignSessions(
      projects: allProjects,
      sessions: [motifDoc, betterSessionInCineCwd, cineSessionInHome]
    )
    #expect(grouped["proj_motif"]?.map(\.sessionID) == ["herdr:w38:p1"])
    #expect(grouped["proj_3d"]?.isEmpty == true)
    #expect(grouped["proj_better"]?.map(\.sessionID) == ["herdr:w36:p7"])
    #expect(grouped["proj_cine"]?.map(\.sessionID) == ["herdr:w36:p5"])
  }

  @Test("Decodes ios_ota_status update payload and compares numeric build numbers")
  func decodesIosOtaUpdatePayload() throws {
    let message = ControlMessage(fields: [
      "t": .string("ios_ota_status"),
      "available": .bool(true),
      "bundleId": .string("com.termbridge.ios"),
      "title": .string("Termbridge"),
      "version": .string("0.1.0"),
      "build": .string("20"),
      "size": .int(5_600_000),
      "notes": .string("支持外网 5G 一键 OTA"),
      "itmsUrl": .string("itms-services://?action=download-manifest&url=https%3A%2F%2Fexample.com%2Fota%2Fmanifest"),
      "installUrl": .string("https://example.com/ota/install?p=abc&s=def"),
    ])
    let update = try #require(message.iosOtaUpdate())
    #expect(update.version == "0.1.0")
    #expect(update.build == "20")
    #expect(update.isNewer(thanBuild: "19") == true)
    #expect(update.isNewer(thanBuild: "20") == false)
    #expect(update.itmsURL?.scheme == "itms-services")
    #expect(update.sizeLabel == "5.3 MB")

    let multiMessage = ControlMessage(fields: [
      "t": .string("ios_ota_status"),
      "available": .bool(true),
      "bundleId": .string("com.termbridge.ios"),
      "title": .string("Termbridge"),
      "version": .string("0.1.0"),
      "build": .string("21"),
      "itmsUrl": .string("itms-services://?action=download-manifest&url=https%3A%2F%2Fexample.com%2Fota%2Ftb"),
      "apps": .array([
        .map([
          "bundleId": .string("com.termbridge.ios"),
          "title": .string("Termbridge"),
          "version": .string("0.1.0"),
          "build": .string("21"),
          "size": .int(2_860_160),
          "itmsUrl": .string("itms-services://?action=download-manifest&url=https%3A%2F%2Fexample.com%2Fota%2Ftb"),
        ]),
        .map([
          "bundleId": .string("com.bytespost.canvas.ios"),
          "title": .string("Motif"),
          "version": .string("0.2.62"),
          "build": .string("447"),
          "size": .int(42_000_000),
          "notes": .string("Canvas iOS OTA"),
          "itmsUrl": .string("itms-services://?action=download-manifest&url=https%3A%2F%2Fexample.com%2Fota%2Fcanvas"),
        ]),
      ]),
    ])
    let apps = multiMessage.iosOtaApps()
    #expect(apps.map(\.bundleID) == ["com.termbridge.ios", "com.bytespost.canvas.ios"])
    #expect(apps.last?.title == "Motif")
    #expect(apps.last?.notes == "Canvas iOS OTA")
  }
}
