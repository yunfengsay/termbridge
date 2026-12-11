import SwiftUI
import WidgetKit

struct TermbridgeWidgetEntry: TimelineEntry {
  let date: Date
  let hostName: String
  let hostID: String
  let sessions: [SessionInfo]
  let isPaired: Bool

  var attentionCount: Int { sessions.filter(\.needsAttention).count }
  var activeCount: Int { sessions.filter(\.isWorking).count }
  var topSession: SessionInfo? { sessions.first }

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
    let sample = SessionInfo(
      sessionID: "herdr:w1:p1",
      command: "agy",
      cols: 100,
      rows: 30,
      createdAtMilliseconds: Date().timeIntervalSince1970 * 1000,
      viewers: 1,
      source: "herdr",
      name: "termbridge",
      workspace: "termbridge",
      paneID: "w1:p1",
      agent: "agy",
      status: "working",
      statusKind: nil,
      progress: 68,
      statusTitle: nil,
      statusApp: "agy",
      cwd: "~/code/termbridge",
      completedAtMilliseconds: nil,
      preview: "运行测试并打包 iOS"
    )
    return TermbridgeWidgetEntry(
      date: Date(),
      hostName: "Mac mini",
      hostID: "mac-sample",
      sessions: [sample],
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
  let entry: TermbridgeWidgetEntry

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

  private var smallView: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Circle()
          .fill(summaryDotColor)
          .frame(width: 7, height: 7)
        Text(entry.hostName)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer(minLength: 2)
      }

      if let top = entry.topSession {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 6) {
            AgentBrandIcon(session: top, statusDotColor: statusColor(top))
              .scaleEffect(0.84)
              .frame(width: 24, height: 24)
            Text(top.statusTag)
              .font(.caption2.weight(.semibold))
              .foregroundStyle(statusColor(top))
              .lineLimit(1)
          }

          Text(top.primaryTitle)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(2)

          if let pct = top.clampedProgress {
            ProgressView(value: Double(pct), total: 100)
              .tint(top.needsAttention ? .red : .blue)
          }
        }
      } else {
        Spacer(minLength: 0)
        Image(systemName: entry.isPaired ? "sparkles" : "desktopcomputer")
          .font(.title2)
          .foregroundStyle(.blue)
        Text(entry.isPaired ? "Global 对话" : "打开配对 Mac")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
      }

      Spacer(minLength: 0)

      HStack {
        Text(summaryBadgeText)
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer()
        Image(systemName: "arrow.up.right")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.tertiary)
      }
    }
    .widgetURL(entry.topSession.map(entry.sessionURL(for:)) ?? URL(string: "termbridge://global")!)
    .containerBackground(.fill.tertiary, for: .widget)
  }

  private var mediumView: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        HStack(spacing: 5) {
          Circle()
            .fill(summaryDotColor)
            .frame(width: 7, height: 7)
          Text(entry.hostName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
        }
        Spacer(minLength: 4)
        quickChip(title: "Global", systemImage: "sparkles", url: "termbridge://global")
        quickChip(title: "通话", systemImage: "phone.fill", url: "termbridge://global/call")
        quickChip(title: "桌面", systemImage: "display", url: "termbridge://desktop")
      }

      Divider()

      if entry.sessions.isEmpty {
        HStack {
          Spacer()
          VStack(spacing: 4) {
            Text(entry.isPaired ? "暂无运行中的会话" : "请先在 App 内配对 Mac")
              .font(.footnote.weight(.medium))
              .foregroundStyle(.secondary)
          }
          Spacer()
        }
        .frame(maxHeight: .infinity)
      } else {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(entry.sessions.prefix(3)) { session in
            Link(destination: entry.sessionURL(for: session)) {
              HStack(spacing: 8) {
                AgentBrandIcon(session: session, statusDotColor: statusColor(session))
                  .scaleEffect(0.76)
                  .frame(width: 22, height: 22)
                Text(session.primaryTitle)
                  .font(.system(size: 13, weight: .medium))
                  .foregroundStyle(.primary)
                  .lineLimit(1)
                Spacer(minLength: 4)
                if let pct = session.clampedProgress {
                  Text("\(pct)%")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
                Text(session.statusTag)
                  .font(.system(size: 10.5, weight: .semibold))
                  .foregroundStyle(statusColor(session))
                  .fixedSize()
              }
            }
          }
        }
        Spacer(minLength: 0)
      }
    }
    .containerBackground(.fill.tertiary, for: .widget)
  }

  private var circularLockView: some View {
    ZStack {
      AccessoryWidgetBackground()
      VStack(spacing: 1) {
        Image(systemName: entry.attentionCount > 0 ? "exclamationmark.bubble.fill" : "phone.fill")
          .font(.system(size: 17, weight: .semibold))
        if entry.activeCount > 0 || entry.attentionCount > 0 {
          Text("\(entry.attentionCount > 0 ? entry.attentionCount : entry.activeCount)")
            .font(.system(size: 10, weight: .bold).monospacedDigit())
        }
      }
    }
    .widgetURL(URL(string: "termbridge://global/call")!)
    .containerBackground(.clear, for: .widget)
  }

  private var rectangularLockView: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 4) {
        Image(systemName: "terminal.fill")
          .font(.caption2)
        Text(entry.hostName)
          .font(.caption.weight(.semibold))
          .lineLimit(1)
      }
      if let top = entry.topSession {
        Text(top.primaryTitle)
          .font(.caption)
          .lineLimit(1)
        Text("\(top.statusTag) · \(summaryBadgeText)")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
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
      } else if entry.activeCount > 0 {
        Text("Termbridge · \(entry.activeCount) 运行中")
      } else {
        Text("Termbridge · \(entry.hostName)")
      }
    } icon: {
      Image(systemName: "terminal.fill")
    }
    .widgetURL(URL(string: "termbridge://global")!)
    .containerBackground(.clear, for: .widget)
  }

  private func quickChip(title: String, systemImage: String, url: String) -> some View {
    Link(destination: URL(string: url)!) {
      HStack(spacing: 3) {
        Image(systemName: systemImage)
          .font(.system(size: 10, weight: .semibold))
        Text(title)
          .font(.system(size: 11, weight: .semibold))
      }
      .foregroundStyle(.primary)
      .padding(.horizontal, 7)
      .padding(.vertical, 4)
      .background(Color.primary.opacity(0.08), in: Capsule())
    }
  }

  private var summaryDotColor: Color {
    if entry.attentionCount > 0 { return .red }
    if entry.activeCount > 0 { return .blue }
    return .secondary.opacity(0.6)
  }

  private var summaryBadgeText: String {
    if entry.attentionCount > 0 {
      return "\(entry.attentionCount) 待处理 · \(entry.sessions.count) 会话"
    }
    if entry.activeCount > 0 {
      return "\(entry.activeCount) 运行中 · \(entry.sessions.count) 会话"
    }
    return entry.sessions.isEmpty ? "随时待命" : "\(entry.sessions.count) 个会话"
  }

  private func statusColor(_ session: SessionInfo) -> Color {
    if session.needsAttention { return .red }
    if session.isWorking { return .blue }
    if session.isDone { return .green }
    return .secondary
  }
}

struct TermbridgeStatusWidget: Widget {
  let kind = "TermbridgeStatusWidget"

  var body: some WidgetConfiguration {
    StaticConfiguration(kind: kind, provider: TermbridgeWidgetProvider()) { entry in
      TermbridgeStatusWidgetView(entry: entry)
    }
    .configurationDisplayName("Termbridge 会话与快捷入口")
    .description("查看 Mac 上的 Agent 状态，一键直达 Global 对话、语音通话或远程桌面。")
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
