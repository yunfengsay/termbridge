import SwiftUI
import WidgetKit

struct TermbridgeWidgetEntry: TimelineEntry {
  let date: Date
  let hostName: String
  let hostID: String
  let sessions: [SessionInfo]
  let isPaired: Bool

  var attentionCount: Int { sessions.filter(\.needsAttention).count }
  var workingCount: Int { sessions.filter(\.isWorking).count }
  var completedCount: Int { sessions.filter(\.isDone).count }
  var topSession: SessionInfo? { sessions.first }
  var secondarySession: SessionInfo? { sessions.dropFirst().first }

  static func live() -> TermbridgeWidgetEntry {
    guard let context = SharedExtensionContextStore.load() else {
      return TermbridgeWidgetEntry(
        date: Date(),
        hostName: "Termbridge",
        hostID: "",
        sessions: [],
        isPaired: false
      )
    }
    let hostName = context.activeSettings?.connectionSettings.displayName ?? "Mac"
    let hostID = context.activeSettings?.hostID ?? ""
    let sessions = SessionInfo.prioritized(context.sessions.map(\.sessionInfo))
    return TermbridgeWidgetEntry(
      date: Date(),
      hostName: hostName,
      hostID: hostID,
      sessions: sessions,
      isPaired: context.activeSettings != nil
    )
  }

  static var placeholder: TermbridgeWidgetEntry {
    let working = SessionInfo(
      sessionID: "herdr:w1:p1",
      command: "codex",
      cols: 100,
      rows: 30,
      createdAtMilliseconds: Date().timeIntervalSince1970 * 1000,
      viewers: 0,
      source: "herdr",
      name: "产品设计",
      workspace: "产品设计",
      paneID: "w38:p2",
      agent: "agy",
      status: "working",
      progress: 68,
      cwd: "~/code/termbridge-oss",
      preview: "优化桌面小组件信息密度与视觉层次"
    )
    let done = SessionInfo(
      sessionID: "herdr:w2:p1",
      command: "codex",
      cols: 100,
      rows: 30,
      createdAtMilliseconds: Date().timeIntervalSince1970 * 1000,
      viewers: 0,
      source: "herdr",
      name: "清理磁盘",
      workspace: "清理磁盘",
      paneID: "w2Q:p1",
      agent: "codex",
      status: "done",
      cwd: "~",
      completedAtMilliseconds: Date().timeIntervalSince1970 * 1000,
      preview: "已释放 20.1 GB 空间"
    )
    let third = SessionInfo(
      sessionID: "herdr:w3:p1",
      command: "claude",
      cols: 100,
      rows: 30,
      createdAtMilliseconds: Date().timeIntervalSince1970 * 1000,
      viewers: 0,
      source: "herdr",
      name: "termbridge",
      workspace: "termbridge",
      paneID: "w2S:p1",
      agent: "codex",
      status: "done",
      cwd: "~/code/termbridge-oss",
      completedAtMilliseconds: Date().timeIntervalSince1970 * 1000
    )
    return TermbridgeWidgetEntry(
      date: Date(),
      hostName: "Mac mini",
      hostID: "mac-sample",
      sessions: [working, done, third],
      isPaired: true
    )
  }

  func sessionURL(for session: SessionInfo) -> URL {
    var components = URLComponents()
    components.scheme = "termbridge"
    components.host = "session"
    components.queryItems = [
      URLQueryItem(name: "host", value: hostID),
      URLQueryItem(name: "id", value: session.sessionID),
      URLQueryItem(name: "name", value: session.displayName),
      URLQueryItem(name: "source", value: session.source),
    ]
    return components.url ?? URL(string: "termbridge://global")!
  }

  /// Concise single-line live tip stripped of noisy CLI prompt chrome.
  static func cleanPreview(for session: SessionInfo) -> String? {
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
      return line
    }
    return nil
  }
}

struct TermbridgeWidgetProvider: TimelineProvider {
  func placeholder(in context: Context) -> TermbridgeWidgetEntry {
    .placeholder
  }

  func getSnapshot(in context: Context, completion: @escaping (TermbridgeWidgetEntry) -> Void) {
    completion(context.isPreview ? .placeholder : .live())
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<TermbridgeWidgetEntry>) -> Void) {
    let entry = TermbridgeWidgetEntry.live()
    let next = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
    completion(Timeline(entries: [entry], policy: .after(next)))
  }
}

struct TermbridgeStatusWidgetView: View {
  @Environment(\.widgetFamily) private var family
  @Environment(\.colorScheme) private var colorScheme
  let entry: TermbridgeWidgetEntry

  private var isDark: Bool { colorScheme == .dark }

  private var surfaceBackground: Color {
    isDark
      ? Color(red: 0.086, green: 0.094, blue: 0.106)
      : Color.white
  }

  private var hairlineColor: Color {
    Color.primary.opacity(isDark ? 0.13 : 0.09)
  }

  private var heroMetric: (count: Int, label: String, color: Color) {
    if entry.attentionCount > 0 {
      return (entry.attentionCount, "待审批", Color(red: 0.92, green: 0.35, blue: 0.05))
    }
    if entry.workingCount > 0 {
      return (entry.workingCount, "工作中", Color(red: 0.15, green: 0.44, blue: 0.96))
    }
    if entry.completedCount > 0 {
      return (entry.completedCount, "已完成", Color(red: 0.10, green: 0.64, blue: 0.33))
    }
    return (entry.sessions.count, "会话", .primary)
  }

  var body: some View {
    switch family {
    case .systemSmall:
      smallView
    case .systemMedium:
      mediumView
    case .accessoryCircular:
      circularLockView
    case .accessoryRectangular:
      rectangularLockView
    case .accessoryInline:
      inlineLockView
    default:
      smallView
    }
  }

  // MARK: - Small (2×2): Crisp Typographic Focal Point + Top 2 Sessions & Live Preview

  private var smallView: some View {
    let hero = heroMetric
    return VStack(alignment: .leading, spacing: 0) {
      if entry.sessions.isEmpty {
        emptySmallState
      } else {
        // Top Zone: Hero numeral (left) + live tallies (right)
        HStack(alignment: .top, spacing: 6) {
          HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(hero.count)")
              .font(.system(size: 30, weight: .bold, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(hero.color)
              .lineLimit(1)
              .minimumScaleFactor(0.75)
            Text(hero.label)
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(hero.color)
              .lineLimit(1)
          }

          Spacer(minLength: 2)

          VStack(alignment: .trailing, spacing: 2) {
            if entry.attentionCount > 0 && entry.workingCount > 0 {
              Text("\(entry.workingCount) 运行")
                .font(.system(size: 10.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Color(red: 0.15, green: 0.44, blue: 0.96))
            } else if entry.completedCount > 0 && hero.label != "已完成" {
              Text("✓ \(entry.completedCount) 完成")
                .font(.system(size: 10.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Color(red: 0.10, green: 0.64, blue: 0.33))
            }
            Text("\(entry.sessions.count) 会话")
              .font(.system(size: 10.5, weight: .medium))
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
          .padding(.top, 2)
        }
        .padding(.bottom, 8)

        Rectangle()
          .fill(hairlineColor)
          .frame(height: 0.5)
          .padding(.bottom, 8)

        // Primary Session: Brand mark + Title + Status/Progress + Live 1-line preview
        if let top = entry.topSession {
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
              AgentBrandIcon(session: top, statusDotColor: statusColor(top))
                .scaleEffect(0.66)
                .frame(width: 19, height: 19)

              Text(top.primaryTitle)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

              Spacer(minLength: 2)

              if let pct = top.clampedProgress {
                Text("\(pct)%")
                  .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                  .monospacedDigit()
                  .foregroundStyle(statusColor(top))
              }
            }

            if let pct = top.clampedProgress {
              ProgressView(value: Double(pct), total: 100)
                .tint(statusColor(top))
                .scaleEffect(x: 1, y: 0.65, anchor: .center)
            } else if let preview = TermbridgeWidgetEntry.cleanPreview(for: top) {
              Text(preview)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(entry.secondarySession == nil ? 2 : 1)
            }
          }
        }

        Spacer(minLength: 4)

        // Secondary Session Row (replaces dead void with real status density)
        if let second = entry.secondarySession {
          Rectangle()
            .fill(hairlineColor)
            .frame(height: 0.5)
            .padding(.bottom, 6)

          HStack(spacing: 5) {
            Circle()
              .fill(statusColor(second))
              .frame(width: 5.5, height: 5.5)
            Text(second.primaryTitle)
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(.primary.opacity(0.86))
              .lineLimit(1)
            Spacer(minLength: 4)
            Text(compactStatusLabel(second))
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(statusColor(second))
              .lineLimit(1)
          }
        }
      }
    }
    .widgetURL(entry.topSession.map(entry.sessionURL(for:)) ?? URL(string: "termbridge://global")!)
    .containerBackground(surfaceBackground, for: .widget)
  }

  private var emptySmallState: some View {
    VStack(alignment: .leading, spacing: 6) {
      Image(systemName: entry.isPaired ? "sparkles" : "desktopcomputer")
        .font(.system(size: 22, weight: .semibold))
        .foregroundStyle(Color(red: 0.15, green: 0.44, blue: 0.96))
      Spacer(minLength: 0)
      Text(entry.isPaired ? "Global 对话" : "配对 Mac")
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(.primary)
      Text(entry.isPaired ? entry.hostName : "打开 Termbridge 扫码")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
  }

  // MARK: - Medium (4×2): Split Command Instrument (Left Hero + Dock | Right Live Feed)

  private var mediumView: some View {
    let hero = heroMetric
    return HStack(spacing: 12) {
      // Left Column (~38%): Host + Hero count + Tally + Minimal hairline dock
      VStack(alignment: .leading, spacing: 0) {
        Text(compactHostName)
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)

        Spacer(minLength: 2)

        HStack(alignment: .firstTextBaseline, spacing: 4) {
          Text("\(hero.count)")
            .font(.system(size: 34, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(hero.color)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
          Text(hero.label)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(hero.color)
            .lineLimit(1)
        }

        Text(mediumSummaryLine)
          .font(.system(size: 10.5, weight: .medium))
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .padding(.top, 2)

        Spacer(minLength: 6)

        // Tesla-style tactile hairline dock (Global | 通话 | 桌面)
        HStack(spacing: 0) {
          dockButton(systemImage: "sparkles", label: "Global", url: "termbridge://global")
          Rectangle().fill(hairlineColor).frame(width: 0.5, height: 18)
          dockButton(systemImage: "phone.fill", label: "通话", url: "termbridge://global/call")
          Rectangle().fill(hairlineColor).frame(width: 0.5, height: 18)
          dockButton(systemImage: "display", label: "桌面", url: "termbridge://desktop")
        }
        .frame(height: 30)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(isDark ? 0.07 : 0.04))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .stroke(hairlineColor, lineWidth: 0.5)
        )
      }
      .frame(width: 112, alignment: .leading)

      Rectangle()
        .fill(hairlineColor)
        .frame(width: 0.5)
        .padding(.vertical, 2)

      // Right Column (~62%): Top 3 Sessions with #1 live preview
      if entry.sessions.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          Text(entry.isPaired ? "当前无活跃会话" : "尚未配对 Mac")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
          Text(entry.isPaired ? "点左下角进入 Global 或远程桌面" : "打开 App 扫描 Mac 配对码")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      } else {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(Array(entry.sessions.prefix(3).enumerated()), id: \.element.id) { index, session in
            if index > 0 {
              Rectangle()
                .fill(hairlineColor)
                .frame(height: 0.5)
                .padding(.vertical, 5)
            }
            Link(destination: entry.sessionURL(for: session)) {
              VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                  if index == 0 {
                    AgentBrandIcon(session: session, statusDotColor: statusColor(session))
                      .scaleEffect(0.66)
                      .frame(width: 19, height: 19)
                  } else {
                    Circle()
                      .fill(statusColor(session))
                      .frame(width: 6, height: 6)
                      .padding(.horizontal, 6.5)
                  }

                  Text(session.primaryTitle)
                    .font(.system(size: index == 0 ? 13.5 : 12.5, weight: index == 0 ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                  Spacer(minLength: 4)

                  if let pct = session.clampedProgress {
                    Text("\(pct)%")
                      .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                      .monospacedDigit()
                      .foregroundStyle(statusColor(session))
                  } else {
                    Text(compactStatusLabel(session))
                      .font(.system(size: 10.5, weight: .semibold))
                      .foregroundStyle(statusColor(session))
                      .fixedSize()
                  }
                }

                if index == 0, let preview = TermbridgeWidgetEntry.cleanPreview(for: session) {
                  Text(preview)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 25)
                }
              }
            }
          }
          Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .containerBackground(surfaceBackground, for: .widget)
  }

  private func dockButton(systemImage: String, label: String, url: String) -> some View {
    Link(destination: URL(string: url)!) {
      Image(systemName: systemImage)
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.primary.opacity(0.82))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .accessibilityLabel(label)
  }

  // MARK: - Lock Screen Accessories

  private var circularLockView: some View {
    let hero = heroMetric
    return ZStack {
      AccessoryWidgetBackground()
      VStack(spacing: 1) {
        Image(systemName: entry.attentionCount > 0
          ? "exclamationmark.circle.fill"
          : (entry.workingCount > 0 ? "bolt.fill" : "checkmark.circle.fill"))
          .font(.system(size: 14, weight: .semibold))
        Text("\(hero.count)")
          .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
      }
    }
    .widgetURL(entry.topSession.map(entry.sessionURL(for:)) ?? URL(string: "termbridge://global")!)
    .containerBackground(.clear, for: .widget)
  }

  private var rectangularLockView: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 4) {
        Text(compactHostName)
          .font(.caption2.weight(.semibold))
          .lineLimit(1)
        Spacer(minLength: 2)
        Text(mediumSummaryLine)
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      if let top = entry.topSession {
        HStack(spacing: 4) {
          Text(top.primaryTitle)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
          Spacer(minLength: 2)
          Text(compactStatusLabel(top))
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        if let preview = TermbridgeWidgetEntry.cleanPreview(for: top) {
          Text(preview)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      } else {
        Text(entry.isPaired ? "点击进入 Global" : "尚未配对")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .widgetURL(entry.topSession.map(entry.sessionURL(for:)) ?? URL(string: "termbridge://global")!)
    .containerBackground(.clear, for: .widget)
  }

  private var inlineLockView: some View {
    Label {
      if let top = entry.topSession, top.needsAttention {
        Text("待审批: \(top.primaryTitle)")
      } else if entry.workingCount > 0 {
        Text("\(entry.workingCount) 运行 · ✓\(entry.completedCount) 完成")
      } else if entry.completedCount > 0 {
        Text("Termbridge · ✓\(entry.completedCount) 完成")
      } else {
        Text("Termbridge · \(compactHostName)")
      }
    } icon: {
      Image(systemName: "terminal.fill")
    }
    .widgetURL(entry.topSession.map(entry.sessionURL(for:)) ?? URL(string: "termbridge://global")!)
    .containerBackground(.clear, for: .widget)
  }

  // MARK: - Formatting Helpers

  private var compactHostName: String {
    let raw = entry.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
    if let range = raw.range(of: "的") {
      let suffix = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
      if !suffix.isEmpty { return suffix }
    }
    return raw.isEmpty ? "Termbridge" : raw
  }

  private var mediumSummaryLine: String {
    if entry.attentionCount > 0 && entry.workingCount > 0 {
      return "运行 \(entry.workingCount) · 完成 \(entry.completedCount)"
    }
    if entry.completedCount > 0 {
      return "完成 \(entry.completedCount) · 共 \(entry.sessions.count)"
    }
    return "共 \(entry.sessions.count) 个会话"
  }

  private func compactStatusLabel(_ session: SessionInfo) -> String {
    if let blocked = session.blockedKindLabel { return blocked }
    if session.isWorking { return "工作中" }
    if session.isDone { return "完成" }
    return "空闲"
  }

  private func statusColor(_ session: SessionInfo) -> Color {
    if session.needsAttention { return Color(red: 0.92, green: 0.35, blue: 0.05) }
    if session.isWorking { return Color(red: 0.15, green: 0.44, blue: 0.96) }
    if session.isDone { return Color(red: 0.10, green: 0.64, blue: 0.33) }
    return .secondary
  }
}

struct TermbridgeStatusWidget: Widget {
  let kind = "TermbridgeStatusWidget"

  var body: some WidgetConfiguration {
    StaticConfiguration(kind: kind, provider: TermbridgeWidgetProvider()) { entry in
      TermbridgeStatusWidgetView(entry: entry)
    }
    .configurationDisplayName("Termbridge Agent 看板")
    .description("一眼查看运行与完成计数、当前 Agent 实时进展，并一键进入会话、Global 或远程桌面。")
    .supportedFamilies([
      .systemSmall,
      .systemMedium,
      .accessoryCircular,
      .accessoryRectangular,
      .accessoryInline,
    ])
  }
}

@main
struct TermbridgeWidgetBundle: WidgetBundle {
  var body: some Widget {
    TermbridgeStatusWidget()
    TermbridgeLiveActivity()
  }
}
