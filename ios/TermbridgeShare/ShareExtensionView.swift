import SwiftUI
import UIKit

/// Native SwiftUI sheet hosted directly inside the iOS Share Extension so users can pick
/// Global or any Mac Agent session and send right over X / Safari / Photos without leaving the app.
struct ShareExtensionView: View {
  @ObservedObject var model: ShareExtensionModel
  let onCancel: () -> Void

  var body: some View {
    NavigationStack {
      ZStack {
        content
        if case .completed(let message) = model.phase {
          completionHUD(message: message)
            .transition(.opacity.combined(with: .scale(scale: 0.94)))
        }
      }
      .navigationTitle("Termbridge")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("取消", action: onCancel)
            .disabled(model.isSending || model.isCompleted)
        }
        ToolbarItem(placement: .confirmationAction) {
          if model.isSending {
            ProgressView()
          } else {
            Button(model.primaryActionTitle, action: model.performPrimaryAction)
              .fontWeight(.semibold)
              .disabled(!model.canPerformPrimaryAction)
          }
        }
      }
    }
  }

  @ViewBuilder
  private var content: some View {
    if case .extracting = model.phase {
      VStack(spacing: 12) {
        ProgressView()
        Text("正在读取分享内容…")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(.systemGroupedBackground))
    } else {
      List {
        if case .failed(let message) = model.phase {
          Section {
            Label(message, systemImage: "exclamationmark.triangle.fill")
              .font(.footnote)
              .foregroundStyle(.red)
          }
        } else if case .sending(let status) = model.phase {
          Section {
            HStack(spacing: 10) {
              ProgressView()
              Text(status)
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
        }

        if let payload = model.payload, !payload.isEmpty {
          Section("分享内容") {
            payloadPreview(payload)
            TextField("补充指令（可选）", text: $model.note, axis: .vertical)
              .lineLimit(1...3)
              .disabled(model.isSending || model.isCompleted)
          }
        }

        Section {
          Button(action: model.selectGlobal) {
            HStack(spacing: 11) {
              Image(systemName: "sparkles")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Color.blue, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
              VStack(alignment: .leading, spacing: 1) {
                Text("Global 对话")
                  .font(.system(size: 15, weight: .semibold))
                  .foregroundStyle(.primary)
                if model.payload?.files.isEmpty == false {
                  Text("含图片/文件时将存入输入框")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
              }
              Spacer()
              if case .global = model.selectedTarget {
                Image(systemName: "checkmark")
                  .font(.system(size: 14, weight: .semibold))
                  .foregroundStyle(Color.accentColor)
              }
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(model.isSending || model.isCompleted)

          ForEach(model.sessions) { session in
            Button {
              model.selectSession(session)
            } label: {
              HStack(spacing: 10) {
                AgentBrandIcon(session: session, statusDotColor: statusColor(session))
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
                if model.isSelected(session) {
                  Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                }
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.isSending || model.isCompleted)
          }

          if model.sessions.isEmpty && !model.hasPairedHost {
            Text("请先打开 Termbridge 完成 Mac 配对")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } header: {
          HStack(spacing: 6) {
            Text("发送到")
            Spacer()
            Circle()
              .fill(model.isConnected ? Color.blue : Color.secondary.opacity(0.5))
              .frame(width: 6, height: 6)
            Text(model.connectionStatusText)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .textCase(nil)
          }
        }

        if let payload = model.payload, !payload.isEmpty {
          Section {
            Button {
              model.stageToComposer(tryOpeningApp: false)
            } label: {
              HStack {
                Image(systemName: "tray.and.arrow.down")
                Text("仅存入对话框（稍后编辑）")
              }
              .font(.subheadline)
              .frame(maxWidth: .infinity, alignment: .center)
            }
            .disabled(model.isSending || model.isCompleted)
          }
        }
      }
      .listStyle(.insetGrouped)
      .scrollDismissesKeyboard(.interactively)
    }
  }

  @ViewBuilder
  private func payloadPreview(_ payload: SharedIncomingPayload) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(payload.links) { card in
        HStack(spacing: 10) {
          Image(systemName: "link")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.blue)
            .frame(width: 28, height: 28)
            .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
          VStack(alignment: .leading, spacing: 1.5) {
            Text(card.displayTitle)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)
            Text(card.host)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer(minLength: 4)
          if payload.links.count + payload.files.count > 1 || !payload.text.isEmpty {
            Button {
              model.removeLink(card.id)
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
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
            ForEach(payload.files) { item in
              ZStack(alignment: .topTrailing) {
                if item.isImage, let data = model.fileBlobs[item.relativePath],
                  let image = UIImage(data: data)
                {
                  Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if item.isVideo, let thumbData = model.fileThumbnails[item.relativePath],
                  let image = UIImage(data: thumbData)
                {
                  ZStack {
                    Image(uiImage: image)
                      .resizable()
                      .scaledToFill()
                      .frame(width: 52, height: 52)
                      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Image(systemName: "play.fill")
                      .font(.system(size: 12, weight: .bold))
                      .foregroundStyle(.white)
                      .padding(5)
                      .background(Color.black.opacity(0.58), in: Circle())
                  }
                } else {
                  HStack(spacing: 6) {
                    Image(systemName: item.isVideo ? "video" : (item.isImage ? "photo" : "doc"))
                      .font(.caption)
                      .foregroundStyle(.secondary)
                    Text(item.fileName)
                      .font(.caption)
                      .lineLimit(1)
                  }
                  .padding(.horizontal, 10)
                  .padding(.vertical, 8)
                  .background(
                    Color(.tertiarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                  )
                }

                if payload.links.count + payload.files.count > 1 || !payload.text.isEmpty {
                  Button {
                    model.removeFile(item.id)
                  } label: {
                    Image(systemName: "xmark.circle.fill")
                      .font(.system(size: 16))
                      .symbolRenderingMode(.palette)
                      .foregroundStyle(.white, .black.opacity(0.65))
                  }
                  .buttonStyle(.plain)
                  .offset(x: 4, y: -4)
                }
              }
              .padding(.top, 4)
            }
          }
        }
      }
    }
    .padding(.vertical, 2)
  }

  private func completionHUD(message: String) -> some View {
    VStack(spacing: 10) {
      Image(systemName: "checkmark.circle.fill")
        .font(.system(size: 38))
        .foregroundStyle(Color.blue)
      Text(message)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.primary)
        .multilineTextAlignment(.center)
    }
    .padding(.horizontal, 24)
    .padding(.vertical, 20)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    .shadow(color: .black.opacity(0.14), radius: 16, y: 6)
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
