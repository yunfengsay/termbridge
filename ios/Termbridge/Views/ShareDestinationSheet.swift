import Combine
import Foundation
import SwiftUI
import UIKit

/// Coordinates handoff of an incoming shared payload from `ShareDestinationSheet`
/// into either `GlobalConversationView` or a specific `TerminalScreen` / `AgentChatScreen`.
@MainActor
final class ShareHandoffStore: ObservableObject {
  static let shared = ShareHandoffStore()

  @Published private(set) var revision = 0
  var activeSessionID: String?

  private var pendingGlobal: [SharedIncomingPayload] = []
  private var pendingBySession: [String: [SharedIncomingPayload]] = [:]

  func stageForGlobal(_ payload: SharedIncomingPayload) {
    pendingGlobal.append(payload)
    revision += 1
  }

  func stage(_ payload: SharedIncomingPayload, forSession sessionID: String) {
    pendingBySession[sessionID, default: []].append(payload)
    revision += 1
  }

  func takeForGlobal() -> [SharedIncomingPayload] {
    guard !pendingGlobal.isEmpty else { return [] }
    let items = pendingGlobal
    pendingGlobal.removeAll()
    return items
  }

  func peekForSession(_ sessionID: String) -> [SharedIncomingPayload] {
    pendingBySession[sessionID] ?? []
  }

  func takeForSession(_ sessionID: String) -> [SharedIncomingPayload] {
    guard let items = pendingBySession.removeValue(forKey: sessionID), !items.isEmpty else {
      return []
    }
    return items
  }
}

/// Reusable share card chip rendered inside composer attachment strips
/// alongside uploaded images and files.
struct SharedLinkCardChip: View {
  enum Style {
    case darkTerminal
    case adaptive
  }

  let card: SharedLinkCard
  let style: Style
  let onRemove: () -> Void

  var body: some View {
    switch style {
    case .darkTerminal:
      HStack(spacing: 8) {
        Image(systemName: "link")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(Color(red: 0.45, green: 0.78, blue: 1.0))
        VStack(alignment: .leading, spacing: 2) {
          Text(card.displayTitle)
            .font(.caption.weight(.medium))
            .foregroundStyle(Color(white: 0.94))
            .lineLimit(1)
          Text(card.host)
            .font(.caption2)
            .foregroundStyle(Color.white.opacity(0.58))
            .lineLimit(1)
        }
        .frame(maxWidth: 190, alignment: .leading)
        Button(action: onRemove) {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(Color.white.opacity(0.70))
            .frame(width: 44, height: 44)
        }
        .accessibilityLabel("移除链接 \(card.displayTitle)")
      }
      .padding(.leading, 12)
      .padding(.trailing, 2)
      .padding(.vertical, 4)
      .background(
        Color.white.opacity(0.11),
        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
      )

    case .adaptive:
      ZStack(alignment: .topTrailing) {
        HStack(spacing: 9) {
          Image(systemName: "link")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Color.blue)
            .frame(width: 28, height: 28)
            .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
          VStack(alignment: .leading, spacing: 2) {
            Text(card.displayTitle)
              .font(.caption.weight(.medium))
              .foregroundStyle(.primary)
              .lineLimit(1)
            Text(card.host)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          .frame(maxWidth: 165, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .frame(height: 58)
        .background(
          Color(.tertiarySystemGroupedBackground),
          in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )

        Button(action: onRemove) {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 18))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .black.opacity(0.7))
        }
        .offset(x: 5, y: -5)
        .accessibilityLabel("移除链接 \(card.displayTitle)")
      }
      .padding(.top, 6)
    }
  }
}

/// Destination chooser presented whenever content is shared into Termbridge from another iOS app.
struct ShareDestinationSheet: View {
  @Environment(\.colorScheme) private var colorScheme
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue
  let payload: SharedIncomingPayload
  let sessions: [SessionInfo]
  let isConnected: Bool
  let isLoading: Bool
  let connectionLabel: String
  let onSelectGlobal: () -> Void
  let onSelectSession: (SessionInfo) -> Void
  let onCancel: () -> Void

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  var body: some View {
    NavigationStack {
      List {
        Section("分享内容") {
          payloadPreview
        }
        .listRowBackground(theme.appSurface)

        Section {
          Button(action: onSelectGlobal) {
            HStack(spacing: 12) {
              Image(systemName: "sparkles")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(theme.appAccent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
              Text("Global 对话")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
              Spacer()
              Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        } header: {
          Text("全局")
        }
        .listRowBackground(theme.appSurface)

        Section {
          if isLoading && sessions.isEmpty {
            HStack(spacing: 10) {
              ProgressView()
              Text("正在加载会话…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
          } else if sessions.isEmpty {
            Text(isConnected ? "暂无活跃会话" : connectionLabel)
              .font(.subheadline)
              .foregroundStyle(.secondary)
          } else {
            ForEach(sessions) { session in
              Button {
                onSelectSession(session)
              } label: {
                HStack(spacing: 10) {
                  AgentBrandIcon(
                    session: session,
                    statusDotColor: statusColor(session),
                    ringBackground: theme.appSurface
                  )
                  VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                      Text(session.primaryTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                      Spacer(minLength: 4)
                      Text(session.statusTag)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(statusColor(session))
                        .fixedSize()
                    }
                    if let meta = sessionMetadata(session) {
                      Text(meta)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    }
                  }
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
            }
          }
        } header: {
          Text("发送到会话")
        }
        .listRowBackground(theme.appSurface)
      }
      .listStyle(.insetGrouped)
      .scrollContentBackground(.hidden)
      .background(theme.appBackground)
      .navigationTitle("发送到")
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(theme.appChrome, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("取消", action: onCancel)
        }
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
  }

  @ViewBuilder
  private var payloadPreview: some View {
    VStack(alignment: .leading, spacing: 10) {
      ForEach(payload.links) { card in
        HStack(spacing: 10) {
          Image(systemName: "link")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Color.blue)
            .frame(width: 30, height: 30)
            .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          VStack(alignment: .leading, spacing: 2) {
            Text(card.displayTitle)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)
            Text(card.url)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
        }
      }

      if !payload.text.isEmpty {
        Text(payload.text)
          .font(.subheadline)
          .foregroundStyle(.primary)
          .lineLimit(3)
      }

      if !payload.files.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(Array(zip(payload.files, payload.resolvedFileURLs)), id: \.0.id) { item, url in
              if item.isImage, let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                  .resizable()
                  .scaledToFill()
                  .frame(width: 52, height: 52)
                  .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
              } else {
                HStack(spacing: 6) {
                  Image(systemName: item.isImage ? "photo" : "doc")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                  Text(item.fileName)
                    .font(.caption)
                    .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                  Color(.tertiarySystemGroupedBackground),
                  in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
              }
            }
          }
        }
      }
    }
    .padding(.vertical, 2)
  }

  private func statusColor(_ session: SessionInfo) -> Color {
    if session.needsAttention { return .red }
    if session.isWorking || session.isActive { return .blue }
    return .secondary
  }

  private func sessionMetadata(_ session: SessionInfo) -> String? {
    var parts: [String] = []
    if let workspace = session.workspace, !workspace.isEmpty, workspace != session.primaryTitle {
      parts.append(workspace)
    }
    if let paneID = session.paneID, !paneID.isEmpty {
      parts.append(paneID)
    } else if let path = session.compactPath {
      parts.append(path)
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }
}
