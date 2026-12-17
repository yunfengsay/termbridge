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
        centerYFraction: call.canStart ? 0.38 : 0.34
      )
      .ignoresSafeArea()
      .contentShape(Rectangle())
      .onTapGesture {
        if call.state.phase == .responding {
          UIImpactFeedbackGenerator(style: .light).impactOccurred()
          call.cancelCurrentResponse()
        }
      }

      VStack(spacing: 0) {
        topBar
          .padding(.horizontal, 16)
          .padding(.top, 10)

        Spacer(minLength: 16)

        // Reserve open stage directly over the borderless fluid orb.
        Color.clear
          .frame(height: call.canStart ? 230 : 240)
          .allowsHitTesting(false)

        if !call.status.isEmpty {
          statusHeader
            .padding(.horizontal, 28)
            .transition(.opacity)
        }

        if let error = call.error {
          Text(error)
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.48))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
              Color.red.opacity(0.14),
              in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .padding(.horizontal, 28)
            .padding(.top, 12)
        }

        liveCaptionsArea
          .padding(.horizontal, 28)
          .padding(.top, 8)

        Spacer(minLength: 12)

        bottomDock
          .padding(.horizontal, 24)
          .padding(.bottom, 28)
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
        Image(systemName: call.isActive ? "chevron.down" : "xmark")
          .font(.system(size: 18, weight: .medium))
          .foregroundStyle(.white.opacity(0.76))
          .frame(width: 44, height: 44, alignment: .leading)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(call.isActive ? "收起" : "关闭")

      Spacer()

      if call.isActive, let started = call.callStartedAt {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
          Text(formatDuration(context.date.timeIntervalSince(started)))
            .font(.system(size: 13, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.42))
        }
      }

      Spacer()

      if let phoneActions {
        Button {
          showPhoneActions = true
        } label: {
          ZStack(alignment: .topTrailing) {
            Image(systemName: "checkmark.shield")
              .font(.system(size: 18, weight: .regular))
              .foregroundStyle(.white.opacity(0.76))
              .frame(width: 44, height: 44, alignment: .trailing)
              .contentShape(Rectangle())
            if phoneActions.pendingCount > 0 {
              Circle()
                .fill(Color(red: 1.0, green: 0.34, blue: 0.34))
                .frame(width: 7, height: 7)
                .offset(x: 2, y: 8)
            }
          }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("手机操作")
      } else {
        Color.clear.frame(width: 44, height: 44)
      }
    }
  }

  private var statusHeader: some View {
    Text(call.status)
      .font(.system(size: 13.5, weight: .medium))
      .tracking(0.35)
      .foregroundStyle(.white.opacity(0.50))
      .multilineTextAlignment(.center)
      .accessibilityIdentifier("call.status")
  }

  @ViewBuilder
  private var liveCaptionsArea: some View {
    if !call.transcript.isEmpty || !call.caption.isEmpty {
      ScrollViewReader { proxy in
        ScrollView(.vertical, showsIndicators: false) {
          VStack(alignment: .center, spacing: 14) {
            if !call.transcript.isEmpty {
              Text(call.transcript)
                .font(.system(size: 15, weight: .regular))
                .tracking(0.15)
                .lineSpacing(5)
                .foregroundStyle(.white.opacity(0.48))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            }
            if !call.caption.isEmpty {
              Text(call.caption)
                .font(.system(size: 19, weight: .regular))
                .tracking(0.2)
                .lineSpacing(7)
                .foregroundStyle(.white.opacity(0.92))
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
            }
            Color.clear
              .frame(height: 1)
              .id("caption.bottom")
          }
          .padding(.top, 28)
          .padding(.bottom, 30)
        }
        .frame(maxHeight: 210)
        .mask(
          LinearGradient(
            stops: [
              .init(color: .clear, location: 0.0),
              .init(color: .black.opacity(0.32), location: 0.10),
              .init(color: .black, location: 0.24),
              .init(color: .black, location: 0.76),
              .init(color: .black.opacity(0.32), location: 0.90),
              .init(color: .clear, location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
          )
        )
        .onChange(of: call.caption) { _, _ in
          withAnimation(.easeOut(duration: 0.18)) {
            proxy.scrollTo("caption.bottom", anchor: .bottom)
          }
        }
        .onChange(of: call.transcript) { _, _ in
          withAnimation(.easeOut(duration: 0.18)) {
            proxy.scrollTo("caption.bottom", anchor: .bottom)
          }
        }
      }
    }
  }

  @ViewBuilder
  private var bottomDock: some View {
    if call.canStart {
      HStack(spacing: 28) {
        if supportsSilentCall {
          dockCircleButton(
            systemImage: useSilentWorkflow ? "speaker.slash.fill" : "speaker.wave.2.fill",
            active: useSilentWorkflow,
            size: 56,
            accessibilityLabel: useSilentWorkflow ? "仅文字回复已开启" : "切换为仅文字回复"
          ) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
              useSilentWorkflow.toggle()
            }
          }
        }

        Button {
          UIImpactFeedbackGenerator(style: .medium).impactOccurred()
          let workflow: BrainWorkflow = (useSilentWorkflow && supportsSilentCall) ? .silent : .standard
          call.start(tier: tier, workflow: workflow)
        } label: {
          Image(systemName: "waveform")
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(connected ? .black : .white.opacity(0.45))
            .frame(width: 72, height: 72)
            .background(
              connected ? Color.white : Color.white.opacity(0.14),
              in: Circle()
            )
            .shadow(color: connected ? Color.white.opacity(0.18) : .clear, radius: 14, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(!connected)
        .accessibilityLabel("开始通话")
        .accessibilityIdentifier("call.start")

        if supportsSilentCall {
          Color.clear.frame(width: 56, height: 56)
        }
      }
    } else {
      HStack(spacing: 20) {
        dockCircleButton(
          systemImage: call.muted ? "mic.slash.fill" : "mic.fill",
          active: call.muted,
          disabled: !call.isActive,
          accessibilityLabel: call.muted ? "取消静音" : "静音"
        ) {
          UIImpactFeedbackGenerator(style: .light).impactOccurred()
          call.toggleMute()
        }

        if call.activeWorkflow == .silent {
          dockCircleButton(
            systemImage: "paperplane.fill",
            active: false,
            disabled: !call.isActive,
            accessibilityLabel: "提交本句"
          ) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            call.commitCurrentUtterance()
          }
        } else {
          dockCircleButton(
            systemImage: call.textOnly ? "speaker.slash.fill" : "speaker.wave.2.fill",
            active: call.textOnly,
            disabled: !call.isActive,
            accessibilityLabel: call.textOnly ? "切换为语音回复" : "切换为仅文字回复"
          ) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            call.setTextOnly(!call.textOnly)
          }
        }

        if call.audioRoute.isExternalAccessory {
          AudioRoutePickerButton()
            .frame(width: 56, height: 56)
            .background(.white.opacity(0.11), in: Circle())
            .accessibilityLabel("切换蓝牙或音频设备")
        } else {
          dockCircleButton(
            systemImage: call.audioRoute.symbolName,
            active: call.audioRoute == .speaker,
            disabled: !call.state.capturesAudio,
            accessibilityLabel: call.audioRoute.label
          ) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            call.toggleSpeaker()
          }
        }

        Button(role: .destructive) {
          UIImpactFeedbackGenerator(style: .medium).impactOccurred()
          call.stop()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 21, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 56, height: 56)
            .background(Color(red: 0.92, green: 0.25, blue: 0.25), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("挂断")
        .accessibilityIdentifier("call.end")
      }
    }
  }

  private func dockCircleButton(
    systemImage: String,
    active: Bool,
    disabled: Bool = false,
    size: CGFloat = 56,
    accessibilityLabel: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .font(.system(size: 20, weight: .medium))
        .foregroundStyle(active ? .black : .white.opacity(0.92))
        .frame(width: size, height: size)
        .background(active ? Color.white : Color.white.opacity(0.11), in: Circle())
    }
    .buttonStyle(.plain)
    .disabled(disabled)
    .opacity(disabled ? 0.36 : 1.0)
    .accessibilityLabel(accessibilityLabel)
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
