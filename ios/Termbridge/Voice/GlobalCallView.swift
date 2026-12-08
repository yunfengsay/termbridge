import AVKit
import SwiftUI

struct GlobalCallView: View {
  @ObservedObject var call: GlobalCallController
  let connected: Bool
  let tier: BrainModelTier
  let supportsSilentCall: Bool
  var autoStart: Bool = false
  var phoneActions: IOSPhoneActionCenter? = nil

  @State private var useSilentWorkflow = false
  @State private var showPhoneActions = false
  @State private var didAutoStart = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    ZStack {
      VoiceAuraOrbView(
        mode: call.auraMode,
        levelProvider: { call.liveAuraEnergy() },
        centerYFraction: call.canStart ? 0.33 : 0.36
      )
      .ignoresSafeArea()

      VStack(spacing: 0) {
        topBar
          .padding(.horizontal, 18)
          .padding(.top, 14)

        Spacer(minLength: 16)

        // Reserve clear stage height directly over the GPU volumetric Siri orb.
        Color.clear
          .frame(height: call.canStart ? 210 : 250)
          .allowsHitTesting(false)

        statusHeader
          .padding(.horizontal, 24)

        if let error = call.error {
          Text(error)
            .font(.footnote.weight(.medium))
            .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.45))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
              Color.red.opacity(0.16),
              in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .padding(.horizontal, 24)
            .padding(.top, 12)
        }

        liveCaptionsArea
          .padding(.horizontal, 24)
          .padding(.top, 14)

        Spacer(minLength: 12)

        bottomDock
          .padding(.horizontal, 22)
          .padding(.bottom, 22)
      }
      .frame(maxWidth: 560)
    }
    .preferredColorScheme(.dark)
    .onAppear {
      if autoStart && !didAutoStart && connected && call.canStart {
        didAutoStart = true
        let workflow: BrainWorkflow = (useSilentWorkflow && supportsSilentCall) ? .silent : .standard
        call.start(tier: tier, workflow: workflow)
      }
    }
    .sheet(isPresented: $showPhoneActions) {
      if let phoneActions {
        PhoneActionsView(center: phoneActions)
      }
    }
  }

  private var topBar: some View {
    HStack {
      Button {
        dismiss()
      } label: {
        Text(call.isActive ? "收起" : "关闭")
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.white.opacity(0.92))
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
          .background(.ultraThinMaterial.opacity(0.65), in: Capsule())
          .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.75))
      }
      .buttonStyle(.plain)

      Spacer()

      if call.isActive {
        activeMetaHeader
      } else {
        Text("Global 语音通话")
          .font(.headline.weight(.semibold))
          .foregroundStyle(.white.opacity(0.94))
      }

      Spacer()

      if let phoneActions {
        Button {
          showPhoneActions = true
        } label: {
          ZStack(alignment: .topTrailing) {
            Image(systemName: "checkmark.shield")
              .font(.system(size: 16, weight: .medium))
              .foregroundStyle(.white.opacity(0.9))
              .frame(width: 36, height: 36)
              .background(.ultraThinMaterial.opacity(0.65), in: Circle())
              .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 0.75))
            if phoneActions.pendingCount > 0 {
              Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
                .offset(x: 1, y: -1)
            }
          }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("手机操作")
      } else {
        Color.clear.frame(width: 36, height: 36)
      }
    }
  }

  private var activeMetaHeader: some View {
    TimelineView(.periodic(from: .now, by: 1.0)) { context in
      HStack(spacing: 8) {
        if let provider = call.activeProviderName {
          Text(providerDisplayName(provider))
            .font(.caption.weight(.medium))
            .foregroundStyle(.white.opacity(0.84))
        }
        if let started = call.callStartedAt {
          Text(formatDuration(context.date.timeIntervalSince(started)))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.56))
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .background(.white.opacity(0.08), in: Capsule())
    }
  }

  private var statusHeader: some View {
    Text(call.status)
      .font(.title3.weight(.semibold))
      .foregroundStyle(.white.opacity(0.95))
      .multilineTextAlignment(.center)
      .accessibilityIdentifier("call.status")
  }

  @ViewBuilder
  private var liveCaptionsArea: some View {
    if !call.transcript.isEmpty || !call.caption.isEmpty {
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          if !call.transcript.isEmpty {
            Text(call.transcript)
              .font(.callout)
              .foregroundStyle(.white.opacity(0.64))
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          if !call.caption.isEmpty {
            Text(call.caption)
              .font(.body)
              .foregroundStyle(.white.opacity(0.94))
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
      }
      .frame(maxHeight: 190)
      .mask(
        LinearGradient(
          stops: [
            .init(color: .clear, location: 0.0),
            .init(color: .black, location: 0.08),
            .init(color: .black, location: 0.90),
            .init(color: .clear, location: 1.0),
          ],
          startPoint: .top,
          endPoint: .bottom
        )
      )
    }
  }

  @ViewBuilder
  private var bottomDock: some View {
    if call.canStart {
      VStack(spacing: 14) {
        Picker("语音模型", selection: $call.provider) {
          Text("自动").tag("auto")
          Text("Qwen Omni").tag("bailian")
          Text("豆包").tag("volcengine")
        }
        .pickerStyle(.segmented)

        if supportsSilentCall {
          Toggle("静默模式（仅文字回复）", isOn: $useSilentWorkflow)
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.9))
            .tint(.blue)
            .padding(.horizontal, 4)
        }

        Button {
          let workflow: BrainWorkflow = (useSilentWorkflow && supportsSilentCall) ? .silent : .standard
          call.start(tier: tier, workflow: workflow)
        } label: {
          Label("开始通话", systemImage: "phone.fill")
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
              connected ? Color(red: 0.14, green: 0.54, blue: 1.0) : Color.white.opacity(0.16),
              in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .disabled(!connected)
        .accessibilityIdentifier("call.start")
      }
    } else {
      VStack(spacing: 18) {
        HStack(spacing: 12) {
          if call.activeWorkflow == .silent {
            Button {
              call.commitCurrentUtterance()
            } label: {
              Label("提交本句", systemImage: "paperplane.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
          } else {
            Button {
              call.setTextOnly(!call.textOnly)
            } label: {
              Label(
                call.textOnly ? "已切仅文字" : "仅文字回复",
                systemImage: call.textOnly ? "text.bubble.fill" : "text.bubble"
              )
              .font(.subheadline.weight(.medium))
              .foregroundStyle(call.textOnly ? .black : .white.opacity(0.92))
              .padding(.horizontal, 16)
              .padding(.vertical, 9)
              .background(call.textOnly ? Color.white : Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)

            if call.state.phase == .responding {
              Button {
                call.cancelCurrentResponse()
              } label: {
                Label("打断", systemImage: "hand.raised.fill")
                  .font(.subheadline.weight(.medium))
                  .foregroundStyle(.white)
                  .padding(.horizontal, 16)
                  .padding(.vertical, 9)
                  .background(Color.red.opacity(0.75), in: Capsule())
              }
              .buttonStyle(.plain)
            }
          }
        }

        HStack(spacing: 22) {
          callCircleButton(
            title: call.muted ? "已静音" : "静音",
            systemImage: call.muted ? "mic.slash.fill" : "mic.fill",
            active: call.muted,
            disabled: !call.isActive
          ) {
            call.toggleMute()
          }

          callCircleButton(
            title: call.audioRoute.label,
            systemImage: call.audioRoute.symbolName,
            active: call.audioRoute == .speaker,
            disabled: !call.state.capturesAudio || call.audioRoute.isExternalAccessory
          ) {
            call.toggleSpeaker()
          }

          VStack(spacing: 6) {
            AudioRoutePickerButton()
              .frame(width: 58, height: 58)
              .background(.white.opacity(0.12), in: Circle())
              .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 0.75))
              .accessibilityLabel("切换蓝牙或音频设备")
            Text("音频")
              .font(.caption2)
              .foregroundStyle(.white.opacity(0.72))
          }

          VStack(spacing: 6) {
            Button(role: .destructive) {
              call.stop()
            } label: {
              Image(systemName: "phone.down.fill")
                .font(.system(size: 23, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 58, height: 58)
                .background(Color(red: 0.94, green: 0.24, blue: 0.24), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("call.end")
            Text("挂断")
              .font(.caption2)
              .foregroundStyle(.white.opacity(0.72))
          }
        }
      }
    }
  }

  private func callCircleButton(
    title: String,
    systemImage: String,
    active: Bool,
    disabled: Bool,
    action: @escaping () -> Void
  ) -> some View {
    VStack(spacing: 6) {
      Button(action: action) {
        Image(systemName: systemImage)
          .font(.system(size: 22, weight: .medium))
          .foregroundStyle(active ? .black : .white)
          .frame(width: 58, height: 58)
          .background(active ? Color.white : Color.white.opacity(0.12), in: Circle())
          .overlay(
            Circle().strokeBorder(active ? Color.clear : Color.white.opacity(0.14), lineWidth: 0.75)
          )
      }
      .buttonStyle(.plain)
      .disabled(disabled)
      .opacity(disabled ? 0.42 : 1.0)

      Text(title)
        .font(.caption2)
        .foregroundStyle(.white.opacity(0.72))
        .lineLimit(1)
        .frame(maxWidth: 64)
    }
  }

  private func providerDisplayName(_ raw: String) -> String {
    switch raw.lowercased() {
    case "bailian": return "Qwen Omni"
    case "volcengine": return "豆包实时语音"
    default: return raw
    }
  }

  private func formatDuration(_ elapsed: TimeInterval) -> String {
    let total = max(0, Int(elapsed))
    let minutes = total / 60
    let seconds = total % 60
    return String(format: "%02d:%02d", minutes, seconds)
  }
}

private struct AudioRoutePickerButton: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let view = AVRoutePickerView()
    view.prioritizesVideoDevices = false
    view.tintColor = .white
    view.activeTintColor = UIColor(red: 0.38, green: 0.76, blue: 1.0, alpha: 1.0)
    return view
  }

  func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
