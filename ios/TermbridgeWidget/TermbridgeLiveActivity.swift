import ActivityKit
import SwiftUI
import WidgetKit

struct TermbridgeLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: AgentLiveActivityAttributes.self) { context in
      TermbridgeLockScreenActivityView(context: context)
        .widgetURL(context.state.deepLinkURL(hostID: context.attributes.hostID))
        .activityBackgroundTint(Color(red: 0.08, green: 0.09, blue: 0.10).opacity(0.84))
        .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      let state = context.state
      let accent = phaseColor(state.phase)
      let destination = state.deepLinkURL(hostID: context.attributes.hostID)

      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HStack(spacing: 6) {
            Image(systemName: phaseSymbol(state.phase))
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(accent)
            Text(state.hostName)
              .font(.caption.weight(.semibold))
              .foregroundStyle(.white.opacity(0.88))
              .lineLimit(1)
          }
          .padding(.leading, 4)
        }

        DynamicIslandExpandedRegion(.trailing) {
          HStack(spacing: 6) {
            if state.phase == .working {
              Text(state.startedAt, style: .timer)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.76))
                .multilineTextAlignment(.trailing)
                .frame(minWidth: 36, alignment: .trailing)
            }
            Text(expandedCountText(state))
              .font(.caption2.weight(.semibold).monospacedDigit())
              .foregroundStyle(accent)
              .lineLimit(1)
          }
          .padding(.trailing, 4)
        }

        DynamicIslandExpandedRegion(.bottom) {
          VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
              Text(state.headlineTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
              Spacer(minLength: 4)
              if let pct = state.headlineProgress {
                Text("\(pct)%")
                  .font(.caption2.weight(.medium).monospacedDigit())
                  .foregroundStyle(.white.opacity(0.72))
              }
              Text(state.headlineStatus)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(accent)
                .lineLimit(1)
            }

            if let pct = state.headlineProgress {
              ProgressView(value: Double(pct), total: 100)
                .tint(accent)
            }

            if !state.headlineTip.isEmpty {
              Text(state.headlineTip)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.74))
                .lineLimit(2)
            }

            if let secondTitle = state.secondaryTitle, let secondStatus = state.secondaryStatus {
              HStack(spacing: 6) {
                Circle()
                  .fill(Color.white.opacity(0.32))
                  .frame(width: 4, height: 4)
                Text(secondTitle)
                  .font(.caption2.weight(.medium))
                  .foregroundStyle(.white.opacity(0.64))
                  .lineLimit(1)
                Spacer(minLength: 4)
                Text(secondStatus)
                  .font(.caption2)
                  .foregroundStyle(.white.opacity(0.54))
                  .lineLimit(1)
              }
              .padding(.top, 1)
            }
          }
          .padding(.horizontal, 6)
          .padding(.top, 2)
          .padding(.bottom, 4)
        }
      } compactLeading: {
        Image(systemName: phaseSymbol(state.phase))
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(accent)
          .padding(.leading, 2)
      } compactTrailing: {
        Text(compactTrailingText(state))
          .font(.system(size: 12, weight: .semibold).monospacedDigit())
          .foregroundStyle(accent)
          .lineLimit(1)
          .padding(.trailing, 2)
      } minimal: {
        minimalBadge(state: state, accent: accent)
      }
      .widgetURL(destination)
      .keylineTint(accent)
    }
  }

  @ViewBuilder
  private func minimalBadge(state: AgentLiveActivitySnapshot, accent: Color) -> some View {
    switch state.phase {
    case .attention:
      Image(systemName: "exclamationmark.circle.fill")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(accent)
    case .working:
      Text("\(max(1, state.workingCount))")
        .font(.system(size: 12, weight: .bold).monospacedDigit())
        .foregroundStyle(accent)
    case .completed:
      Image(systemName: "checkmark.circle.fill")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(accent)
    case .idle:
      Image(systemName: "terminal.fill")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.white.opacity(0.78))
    }
  }

  private func phaseSymbol(_ phase: AgentLiveActivitySnapshot.Phase) -> String {
    switch phase {
    case .attention: return "exclamationmark.circle.fill"
    case .working: return "bolt.fill"
    case .completed: return "checkmark.circle.fill"
    case .idle: return "terminal.fill"
    }
  }

  private func phaseColor(_ phase: AgentLiveActivitySnapshot.Phase) -> Color {
    switch phase {
    case .attention: return Color.orange
    case .working: return Color(red: 0.36, green: 0.68, blue: 1.0)
    case .completed: return Color(red: 0.28, green: 0.84, blue: 0.48)
    case .idle: return Color.white.opacity(0.75)
    }
  }

  private func compactTrailingText(_ state: AgentLiveActivitySnapshot) -> String {
    switch state.phase {
    case .attention:
      return "\(state.attentionCount)待审"
    case .working:
      if state.completedCount > 0 {
        return "\(state.workingCount)/\(state.workingCount + state.completedCount)"
      }
      return "\(state.workingCount)运行"
    case .completed:
      return "✓\(max(1, state.completedCount))"
    case .idle:
      return "\(state.totalCount)"
    }
  }

  private func expandedCountText(_ state: AgentLiveActivitySnapshot) -> String {
    if state.attentionCount > 0 {
      return "\(state.attentionCount) 待处理 · 完成 \(state.completedCount)"
    }
    if state.workingCount > 0 {
      return "运行 \(state.workingCount) · 完成 \(state.completedCount)"
    }
    if state.completedCount > 0 {
      return "已完成 \(state.completedCount) · 共 \(state.totalCount)"
    }
    return "共 \(state.totalCount) 个会话"
  }
}

/// Lock Screen presentation tuned for Always-On Display (`isLuminanceReduced`):
/// pauses second-level timer rendering and reduces non-essential detail when dimmed.
private struct TermbridgeLockScreenActivityView: View {
  @Environment(\.isLuminanceReduced) private var isLuminanceReduced
  let context: ActivityViewContext<AgentLiveActivityAttributes>

  var body: some View {
    let state = context.state
    let accent = phaseColor(state.phase)

    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: phaseSymbol(state.phase))
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(isLuminanceReduced ? .white.opacity(0.72) : accent)
        Text(state.hostName)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.65 : 0.84))
          .lineLimit(1)
        Spacer(minLength: 4)
        if state.phase == .working && !isLuminanceReduced {
          Text(state.startedAt, style: .timer)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.68))
            .multilineTextAlignment(.trailing)
        }
        Text(expandedCountText(state))
          .font(.caption2.weight(.semibold).monospacedDigit())
          .foregroundStyle(isLuminanceReduced ? .white.opacity(0.72) : accent)
          .lineLimit(1)
      }

      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(state.headlineTitle)
          .font(.headline)
          .foregroundStyle(.white)
          .lineLimit(1)
        Spacer(minLength: 4)
        if let pct = state.headlineProgress {
          Text("\(pct)%")
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.75))
        }
        Text(state.headlineStatus)
          .font(.caption.weight(.semibold))
          .foregroundStyle(isLuminanceReduced ? .white.opacity(0.78) : accent)
          .lineLimit(1)
      }

      if let pct = state.headlineProgress, !isLuminanceReduced {
        ProgressView(value: Double(pct), total: 100)
          .tint(accent)
      }

      if !state.headlineTip.isEmpty {
        Text(state.headlineTip)
          .font(.footnote)
          .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.65 : 0.78))
          .lineLimit(isLuminanceReduced ? 1 : 2)
      }

      if !isLuminanceReduced, let secondTitle = state.secondaryTitle, let secondStatus = state.secondaryStatus {
        HStack(spacing: 6) {
          Text(secondTitle)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.white.opacity(0.62))
            .lineLimit(1)
          Spacer(minLength: 4)
          Text(secondStatus)
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.54))
            .lineLimit(1)
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 14)
  }

  private func phaseSymbol(_ phase: AgentLiveActivitySnapshot.Phase) -> String {
    switch phase {
    case .attention: return "exclamationmark.circle.fill"
    case .working: return "bolt.fill"
    case .completed: return "checkmark.circle.fill"
    case .idle: return "terminal.fill"
    }
  }

  private func phaseColor(_ phase: AgentLiveActivitySnapshot.Phase) -> Color {
    switch phase {
    case .attention: return Color.orange
    case .working: return Color(red: 0.36, green: 0.68, blue: 1.0)
    case .completed: return Color(red: 0.28, green: 0.84, blue: 0.48)
    case .idle: return Color.white.opacity(0.75)
    }
  }

  private func expandedCountText(_ state: AgentLiveActivitySnapshot) -> String {
    if state.attentionCount > 0 {
      return "\(state.attentionCount) 待处理 · 完成 \(state.completedCount)"
    }
    if state.workingCount > 0 {
      return "运行 \(state.workingCount) · 完成 \(state.completedCount)"
    }
    if state.completedCount > 0 {
      return "已完成 \(state.completedCount) · 共 \(state.totalCount)"
    }
    return "共 \(state.totalCount) 个会话"
  }
}
