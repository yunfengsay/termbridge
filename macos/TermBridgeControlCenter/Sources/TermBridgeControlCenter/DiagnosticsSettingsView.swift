import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsSettingsView: View {
    @State private var result: String?
    @State private var resultIsError = false
    @State private var exporting = false

    var body: some View {
        SettingsPageScaffold(
            title: "诊断日志",
            subtitle: "自动记录连接阶段、网络错误、配置保存与内网服务状态，方便排查故障。"
        ) {
            SettingsCardSection(
                "日志策略",
                footer: "重现一次问题后导出日志；客户端和作为内网服务的 Mac 都可分别导出。"
            ) {
                SettingsFormRow(
                    "保留周期",
                    subtitle: "保留今天及前两天的日志，过期自动删除",
                    icon: "clock"
                ) {
                    SettingsStatusLabel(text: "3 天", tone: .neutral)
                }

                SettingsRowDivider(leadingInset: 56)

                SettingsFormRow(
                    "单日容量上限",
                    subtitle: "写满后自动循环覆盖当天最早的记录",
                    icon: "internaldrive"
                ) {
                    SettingsStatusLabel(text: "8 MB / 天", tone: .neutral)
                }

                SettingsRowDivider(leadingInset: 56)

                SettingsFormRow(
                    "隐私边界",
                    subtitle: "不记录密码、配对码、终端内容或聊天内容；仅包含连接地址以定位网络问题",
                    icon: "lock.shield"
                ) {
                    SettingsStatusLabel(text: "已脱敏", tone: .neutral)
                }
            }

            SettingsCardSection("导出与存储") {
                SettingsFormRow(
                    "日志目录",
                    subtitle: AppDiagnostics.directory.path,
                    icon: "folder"
                ) {
                    Button("打开日志文件夹") { NSWorkspace.shared.open(AppDiagnostics.directory) }
                        .controlSize(.small)
                }

                SettingsRowDivider(leadingInset: 0)

                HStack(spacing: 10) {
                    Button("导出日志…") { export() }
                        .buttonStyle(.borderedProminent)
                        .disabled(exporting)
                    if exporting { ProgressView().controlSize(.small) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if let result {
                    SettingsCallout(text: result, tone: resultIsError ? .error : .positive)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
            }
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.title = "导出诊断日志"
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "TermBridge-diagnostics.log"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporting = true
        result = nil
        Task { @MainActor in
            defer { exporting = false }
            do {
                try await AppDiagnostics.shared.export(to: url)
                resultIsError = false
                result = "日志已导出至 \(url.lastPathComponent)。"
            } catch {
                resultIsError = true
                result = "无法写入日志文件，请检查目录权限和磁盘空间。"
            }
        }
    }
}
