import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

enum AgentLiveActivityMode: String, CaseIterable, Identifiable, Sendable {
  case changesOnly = "changes"
  case liveProgress = "live"
  case off = "off"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .changesOnly: return "仅变化提醒"
    case .liveProgress: return "实时显示运行"
    case .off: return "关闭"
    }
  }
}

enum AgentLiveActivityPreference {
  static let defaultsKey = "termbridge.liveActivity.enabled"
  static let modeDefaultsKey = "termbridge.liveActivity.mode"

  static func mode(defaults: UserDefaults = .standard) -> AgentLiveActivityMode {
    if let raw = defaults.string(forKey: modeDefaultsKey),
      let parsed = AgentLiveActivityMode(rawValue: raw)
    {
      return parsed
    }
    if defaults.object(forKey: defaultsKey) != nil && !defaults.bool(forKey: defaultsKey) {
      return .off
    }
    return .changesOnly
  }

  static func setMode(_ mode: AgentLiveActivityMode, defaults: UserDefaults = .standard) {
    defaults.set(mode.rawValue, forKey: modeDefaultsKey)
    defaults.set(mode != .off, forKey: defaultsKey)
  }

  static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
    mode(defaults: defaults) != .off
  }

  static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
    setMode(enabled ? .changesOnly : .off, defaults: defaults)
  }
}

/// Pure, bounded snapshot shared by the main app and `TermbridgeWidget` Dynamic Island / Lock Screen Live Activity.
struct AgentLiveActivitySnapshot: Codable, Hashable, Sendable {
  enum Phase: String, Codable, Hashable, Sendable {
    case attention
    case working
    case completed
    case idle
  }

  let hostName: String
  let workingCount: Int
  let completedCount: Int
  let attentionCount: Int
  let totalCount: Int
  let phase: Phase
  let headlineTitle: String
  let headlineStatus: String
  let headlineTip: String
  let headlineSessionID: String?
  let headlineSource: String?
  let headlineProgress: Int?
  let secondaryTitle: String?
  let secondaryStatus: String?
  let startedAt: Date
  let updatedAt: Date

  func deepLinkURL(hostID: String) -> URL {
    if let sessionID = headlineSessionID, !sessionID.isEmpty {
      var components = URLComponents()
      components.scheme = "termbridge"
      components.host = "session"
      components.queryItems = [
        URLQueryItem(name: "host", value: hostID),
        URLQueryItem(name: "id", value: sessionID),
        URLQueryItem(name: "name", value: headlineTitle),
        URLQueryItem(name: "source", value: headlineSource ?? "herdr"),
      ]
      if let url = components.url { return url }
    }
    var components = URLComponents()
    components.scheme = "termbridge"
    components.host = "global"
    if !hostID.isEmpty {
      components.queryItems = [URLQueryItem(name: "host", value: hostID)]
    }
    return components.url ?? URL(string: "termbridge://global")!
  }

  /// Derives a crisp, non-noisy Live Activity state from the current prioritized session list.
  /// - `.changesOnly` (default): only appears on real state changes (needs approval/error or freshly completed within 2m).
  /// - `.liveProgress`: also stays visible while an Agent is actively working.
  static func build(
    hostName: String,
    sessions: [SessionInfo],
    newlyCompleted: [SessionInfo] = [],
    mode: AgentLiveActivityMode = .changesOnly,
    previousStartedAt: Date? = nil,
    now: Date = Date()
  ) -> AgentLiveActivitySnapshot? {
    guard mode != .off else { return nil }
    let ordered = SessionInfo.prioritized(sessions)
    let attention = ordered.filter(\.needsAttention)
    let working = ordered.filter(\.isWorking)
    let done = ordered.filter(\.isDone)

    let recentCompletedWindow: TimeInterval = 2 * 60
    let recentDone = done.first { session in
      guard let completedAt = session.completedAt else { return false }
      let age = now.timeIntervalSince(completedAt)
      return age >= -5 && age <= recentCompletedWindow
    }

    let phase: Phase
    let primary: SessionInfo?
    let statusLabel: String
    if let firstAttention = attention.first {
      phase = .attention
      primary = firstAttention
      statusLabel = firstAttention.blockedKindLabel.map { "等待\($0)" } ?? "等待确认"
    } else if let justFinished = newlyCompleted.first {
      phase = .completed
      primary = justFinished
      statusLabel = "刚刚完成"
    } else if mode == .liveProgress, let firstWorking = working.first {
      phase = .working
      primary = firstWorking
      statusLabel = "工作中"
    } else if let recentDone {
      phase = .completed
      primary = recentDone
      statusLabel = "刚刚完成"
    } else {
      return nil
    }

    let secondary = ordered.first { candidate in
      guard let primaryID = primary?.sessionID else { return false }
      return candidate.sessionID != primaryID && (candidate.needsAttention || candidate.isWorking || candidate.isDone)
    }

    let headlineTitle = String((primary?.primaryTitle ?? hostName).prefix(48))
    let headlineTip = Self.cleanTip(for: primary, hostName: hostName)

    let startedAt: Date
    if phase == .working {
      startedAt = previousStartedAt ?? primary?.createdAt ?? now
    } else {
      startedAt = primary?.completedAt ?? now
    }

    return AgentLiveActivitySnapshot(
      hostName: String(hostName.prefix(32)),
      workingCount: working.count,
      completedCount: done.count,
      attentionCount: attention.count,
      totalCount: ordered.count,
      phase: phase,
      headlineTitle: headlineTitle,
      headlineStatus: statusLabel,
      headlineTip: headlineTip,
      headlineSessionID: primary?.sessionID,
      headlineSource: primary?.source,
      headlineProgress: primary?.clampedProgress,
      secondaryTitle: secondary.map { String($0.primaryTitle.prefix(32)) },
      secondaryStatus: secondary?.statusTag,
      startedAt: startedAt,
      updatedAt: now
    )
  }

  /// Strips noisy CLI chrome (e.g. Shift+Tab hints) and keeps a concise single-line tip.
  private static func cleanTip(for session: SessionInfo?, hostName: String) -> String {
    guard let session else { return hostName }
    let candidates: [String?] = [
      session.blockedActionTitle != nil ? session.preview : nil,
      session.preview,
      session.statusTitle,
      session.compactPath,
    ]
    for raw in candidates {
      guard let raw else { continue }
      var line = raw
        .replacingOccurrences(of: "\r\n", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if line.hasPrefix("▸ agent ▸ agent") {
        line = String(line.dropFirst("▸ agent ".count))
      }
      let lowered = line.lowercased()
      if line.isEmpty
        || line == session.primaryTitle
        || lowered.contains("press shift+tab to switch agent modes")
        || lowered.contains("shift+tab to cycle")
      {
        continue
      }
      return String(line.prefix(96))
    }
    return ""
  }

  /// Structural equality ignoring `updatedAt` / `startedAt` drift so ActivityKit updates only fire on real changes.
  func isEquivalentContent(to other: AgentLiveActivitySnapshot) -> Bool {
    hostName == other.hostName
      && workingCount == other.workingCount
      && completedCount == other.completedCount
      && attentionCount == other.attentionCount
      && totalCount == other.totalCount
      && phase == other.phase
      && headlineTitle == other.headlineTitle
      && headlineStatus == other.headlineStatus
      && headlineTip == other.headlineTip
      && headlineSessionID == other.headlineSessionID
      && headlineProgress == other.headlineProgress
      && secondaryTitle == other.secondaryTitle
      && secondaryStatus == other.secondaryStatus
  }
}

#if canImport(ActivityKit) && os(iOS)
struct AgentLiveActivityAttributes: ActivityAttributes {
  public typealias ContentState = AgentLiveActivitySnapshot

  let hostID: String
}
#endif
