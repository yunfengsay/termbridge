import AVKit
import SwiftUI

struct GlobalCallView: View {
  @ObservedObject var call: GlobalCallController
  let connected: Bool
  let tier: BrainModelTier
  let supportsSilentCall: Bool
  var phoneActions: IOSPhoneActionCenter? = nil
  @State private var useSilentWorkflow = false
  @State private var showPhoneActions = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      VStack(spacing: 20) {
        Spacer(minLength: 8)

        voiceIndicator

        VStack(spacing: 6) {
          Text(call.status)
            .font(.title3.weight(.semibold))
            .accessibilityIdentifier("call.status")
          if let provider = call.activeProviderName, call.isActive {
            Text(providerDisplayName(provider))
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
          }
        }

        if let error = call.error {
          Text(error)
            .font(.footnote)
            .foregroundStyle(.red)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
        }

        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            if !call.transcript.isEmpty {
              Text(call.transcript)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !call.caption.isEmpty {
              Text(call.caption)
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 4)
        }
        .frame(maxHeight: 220)

        if call.canStart {
          VStack(spacing: 12) {
            Picker("语音模型", selection: $call.provider) {
              Text("自动").tag("auto")
              Text("Qwen Omni").tag("bailian")
              Text("豆包").tag("volcengine")
            }
            .pickerStyle(.segmented)

            if supportsSilentCall {
              Toggle("静默模式（仅文字回复）", isOn: $useSilentWorkflow)
                .font(.subheadline)
            }
          }
          .padding(14)
          .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
          )
        } else {
          HStack(spacing: 12) {
            if call.activeWorkflow == .silent {
              Button("提交本句", systemImage: "paperplane.fill") {
                call.commitCurrentUtterance()
              }
              .buttonStyle(.bordered)
            } else {
              Toggle(
                "仅文字回复",
                isOn: Binding(get: { call.textOnly }, set: call.setTextOnly)
              )
              .toggleStyle(.button)
              .buttonStyle(.bordered)

              if call.state.phase == .responding {
                Button("打断", systemImage: "hand.raised.fill") {
                  call.cancelCurrentResponse()
                }
                .buttonStyle(.bordered)
                .tint(.red)
              }
            }
          }
        }

        audioControls

        if call.canStart {
          Button {
            let workflow: BrainWorkflow = (useSilentWorkflow && supportsSilentCall) ? .silent : .standard
            call.start(tier: tier, workflow: workflow)
          } label: {
            Label("开始通话", systemImage: "phone.fill")
              .font(.headline)
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
          }
          .buttonStyle(.borderedProminent)
          .disabled(!connected)
          .accessibilityIdentifier("call.start")
        } else {
          Button(role: .destructive) {
            call.stop()
          } label: {
            Label("挂断通话", systemImage: "phone.down.fill")
              .font(.headline)
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
          }
          .buttonStyle(.borderedProminent)
          .tint(.red)
          .accessibilityIdentifier("call.end")
        }

        Spacer(minLength: 4)
      }
      .padding(20)
      .frame(maxWidth: 560)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(.systemGroupedBackground))
      .navigationTitle("Global 语音通话")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(call.isActive ? "收起" : "完成") { dismiss() }
        }
        if let phoneActions {
          ToolbarItem(placement: .primaryAction) {
            Button {
              showPhoneActions = true
            } label: {
              ZStack(alignment: .topTrailing) {
                Image(systemName: "checkmark.shield")
                if phoneActions.pendingCount > 0 {
                  Circle().fill(Color.red).frame(width: 6, height: 6).offset(x: 3, y: -2)
                }
              }
            }
            .accessibilityLabel("手机操作")
          }
        }
      }
      .sheet(isPresented: $showPhoneActions) {
        if let phoneActions {
          PhoneActionsView(center: phoneActions)
        }
      }
    }
  }

  private var voiceIndicator: some View {
    let activeScale = call.isActive && !call.muted ? (1.0 + CGFloat(call.inputLevel) * 0.22) : 1.0
    let accent: Color = {
      switch call.state.phase {
      case .listening, .responding, .tool: return call.muted ? .secondary : .blue
      case .connecting, .permission: return .secondary
      case .stopping: return .red
      case .idle: return .secondary
      }
    }()

    return ZStack {
      Circle()
        .fill(accent.opacity(call.isActive ? 0.14 : 0.06))
        .frame(width: 108, height: 108)
        .scaleEffect(activeScale)
        .animation(.easeOut(duration: 0.12), value: call.inputLevel)
      Image(systemName: call.isActive ? (call.muted ? "mic.slash.fill" : "waveform") : "phone.fill")
        .font(.system(size: 38, weight: .medium))
        .foregroundStyle(accent)
    }
  }

  private var audioControls: some View {
    HStack(spacing: 14) {
      Button {
        call.toggleMute()
      } label: {
        Label(call.muted ? "取消静音" : "静音", systemImage: call.muted ? "mic.slash.fill" : "mic.fill")
          .font(.subheadline.weight(.medium))
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)
      .tint(call.muted ? .red : .primary)
      .disabled(!call.isActive)

      Button {
        call.toggleSpeaker()
      } label: {
        Label(call.audioRoute.label, systemImage: call.audioRoute.symbolName)
          .font(.subheadline.weight(.medium))
          .lineLimit(1)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)
      .disabled(!call.state.capturesAudio || call.audioRoute.isExternalAccessory)

      AudioRoutePickerButton()
        .frame(width: 44, height: 36)
        .accessibilityLabel("切换蓝牙或音频设备")
    }
  }

  private func providerDisplayName(_ raw: String) -> String {
    switch raw.lowercased() {
    case "bailian": return "Qwen Omni"
    case "volcengine": return "豆包实时语音"
    default: return raw
    }
  }
}

private struct AudioRoutePickerButton: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let view = AVRoutePickerView()
    view.prioritizesVideoDevices = false
    view.tintColor = .label
    view.activeTintColor = .systemBlue
    return view
  }

  func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
