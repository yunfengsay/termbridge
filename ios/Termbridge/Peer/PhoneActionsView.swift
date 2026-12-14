import SwiftUI

struct PhoneActionsView: View {
  @ObservedObject var center: IOSPhoneActionCenter
  var actionID: String? = nil
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  private var visibleEntries: [IOSPhoneActionCenter.Entry] {
    center.entries.filter { actionID == nil || $0.id == actionID }
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text("来自 \(center.hostName) 的原生手机操作请求。仅支持已实现的日历、提醒事项与照片数量统计；每项操作均需你在本机手动确认。")
            .font(.footnote)
            .foregroundStyle(.secondary)
          if let error = center.error {
            Text(error).font(.footnote).foregroundStyle(.red)
          }
        }
        .listRowBackground(theme.appSurface)

        if visibleEntries.isEmpty {
          Section {
            Text("暂无待审批或历史手机操作。")
              .foregroundStyle(.secondary)
          }
          .listRowBackground(theme.appSurface)
        } else {
          ForEach(visibleEntries) { entry in
            Section(entry.request.action) {
              Text(entry.request.approvalDescription)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
              Text(entry.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
              if entry.state == "awaiting_user" {
                HStack(spacing: 12) {
                  Button("批准执行") { center.approve(entry) }
                    .buttonStyle(.borderedProminent)
                  Button("拒绝", role: .destructive) { center.deny(entry) }
                    .buttonStyle(.bordered)
                }
              } else {
                Text(stateLabel(entry.state))
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(stateColor(entry.state))
              }
            }
            .listRowBackground(theme.appSurface)
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(theme.appBackground)
      .navigationTitle("手机操作")
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(theme.appChrome, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("完成") { dismiss() }
        }
      }
    }
  }

  private func stateLabel(_ state: String) -> String {
    switch state {
    case "completed": return "已完成"
    case "failed": return "执行失败"
    case "denied": return "已拒绝"
    case "cancelled": return "已取消"
    case "expired": return "已过期"
    case "running": return "执行中"
    default: return state
    }
  }

  private func stateColor(_ state: String) -> Color {
    switch state {
    case "failed", "denied": return .red
    case "running": return .blue
    default: return .secondary
    }
  }
}
