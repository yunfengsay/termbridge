import AVFoundation
import Combine
import UIKit

@MainActor
final class GlobalCallController: ObservableObject {
  @Published private(set) var state = GlobalCallState()
  @Published private(set) var caption = ""
  @Published private(set) var transcript = ""
  @Published private(set) var activeToolSummary: String?
  @Published private(set) var activeProviderName: String?
  @Published private(set) var error: String?
  @Published private(set) var speaker = UserDefaults.standard.bool(forKey: "voice.speaker")
  @Published private(set) var audioRoute: VoiceAudioRoute = .earpiece
  @Published private(set) var muted = false
  @Published private(set) var inputLevel: Float = 0
  @Published private(set) var outputLevel: Float = 0
  @Published private(set) var callStartedAt: Date?
  @Published private(set) var activeWorkflow: BrainWorkflow = .standard
  @Published var provider = UserDefaults.standard.string(forKey: "voice.provider") ?? "auto"
  @Published var textOnly = false

  var send: (([String: MessagePackValue]) -> Bool)?

  private let audio = CallAudioEngine()
  private var timeout: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []
  private var audioStarted = false
  private var hasUncommittedSilentAudio = false
  private var isInterrupted = false
  private var sentFirstInputChunk = false
  private var speakerBargeInFrames = 0
  private let inFlightInputBudget = DispatchSemaphore(value: 8)

  var isActive: Bool { state.isActive }
  var canStart: Bool { state.phase == .idle }

  var status: String {
    if isInterrupted { return "通话已暂时中断" }
    switch state.phase {
    case .idle: return ""
    case .permission: return "请求麦克风权限…"
    case .connecting: return "正在接通…"
    case .listening: return muted ? "已静音" : (activeWorkflow == .silent ? "仅文字聆听" : "正在聆听")
    case .responding: return textOnly ? "正在文字回复" : "正在回复"
    case .tool: return activeToolSummary ?? "正在调用工具…"
    case .stopping: return "正在挂断…"
    }
  }

  /// Current volumetric aura mode for the Siri-style orb.
  var auraMode: VoiceAuraMode {
    if isInterrupted { return .muted }
    switch state.phase {
    case .idle: return .idle
    case .permission, .connecting, .stopping: return .connecting
    case .listening: return muted ? .muted : .listening
    case .responding: return .speaking
    case .tool: return .tool
    }
  }

  /// Lock-free instantaneous audio energy (`0...1`) sampled by the 60/120 Hz orb render loop.
  func liveAuraEnergy() -> Float {
    guard isActive, !isInterrupted else { return 0 }
    let mic = muted ? Float(0) : audio.liveInputLevel
    let playback = textOnly ? Float(0) : audio.liveOutputLevel
    switch state.phase {
    case .responding:
      return max(playback, mic * 0.45)
    case .listening, .tool:
      return max(mic, playback * 0.65)
    case .idle, .permission, .connecting, .stopping:
      return 0
    }
  }

  func start(tier: BrainModelTier, workflow: BrainWorkflow) {
    guard let id = state.begin() else { return }
    error = nil
    caption = ""
    transcript = ""
    activeToolSummary = nil
    activeProviderName = nil
    muted = false
    inputLevel = 0
    outputLevel = 0
    callStartedAt = nil
    isInterrupted = false
    hasUncommittedSilentAudio = false
    sentFirstInputChunk = false
    speakerBargeInFrames = 0
    activeWorkflow = workflow
    if workflow == .silent { textOnly = true }

    observeAudioSession()
    UIApplication.shared.isIdleTimerDisabled = true

    Task { [weak self] in
      let allowed = await withCheckedContinuation { done in
        AVAudioApplication.requestRecordPermission { done.resume(returning: $0) }
      }
      guard let self, self.state.requestID == id else { return }
      guard allowed else {
        self.stop(error: "请在系统设置中允许 Termbridge 访问麦克风。")
        return
      }
      guard self.state.permissionGranted(for: id) else { return }

      let storedProvider = UserDefaults.standard.string(forKey: "voice.provider") ?? self.provider
      let selectedProvider = ["auto", "bailian", "volcengine"].contains(storedProvider) ? storedProvider : "auto"
      self.provider = selectedProvider
      UserDefaults.standard.set(selectedProvider, forKey: "voice.provider")
      self.recordDiagnostic("remote_start_requested", requestID: id, fields: [
        "preference": selectedProvider,
        "workflow": workflow.rawValue,
      ])

      var fields: [String: MessagePackValue] = [
        "t": .string("brain_voice_start"),
        "requestId": .string(id),
        "locale": .string(Locale.current.identifier),
        "sendKeyword": .string("发送"),
        "turnControl": .string("provider"),
        "mode": .string("call"),
        "workflow": .string(workflow.rawValue),
        "modelTier": .string(tier.rawValue),
        "outputMode": .string(self.textOnly ? "text" : "voice"),
        "provider": .string(selectedProvider),
      ]
      let backend = GlobalBrainBackend.from(
        rawValue: UserDefaults.standard.string(forKey: GlobalBrainBackend.defaultsKey)
      )
      if backend == .localAgy {
        fields["backend"] = .string(backend.rawValue)
        let model = (UserDefaults.standard.string(forKey: GlobalBrainBackend.localModelDefaultsKey) ?? "")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty && model != LocalBrainModelOption.autoFollowMac.id {
          fields["localModel"] = .string(model)
        }
      }
      if workflow == .silent {
        fields["outputMode"] = .string("text")
      }

      guard self.send?(fields) == true else {
        self.stop(error: "Host 连接未就绪，无法发起通话。")
        return
      }

      self.timeout = Task { [weak self] in
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled, let self, self.state.requestID == id, self.state.phase == .connecting else {
          return
        }
        self.stop(error: "语音服务响应超时，请稍后重试。")
      }
    }
  }

  func receive(_ message: ControlMessage) {
    guard let id = state.requestID, message.string("requestId") == id else { return }
    switch message.type {
    case "brain_voice_ready":
      guard state.ready(for: id) else { return }
      timeout?.cancel()
      timeout = nil
      activeProviderName = message.string("provider")
      callStartedAt = Date()
      recordDiagnostic("remote_ready", requestID: id, fields: [
        "model": message.string("model") ?? "",
        "connectLatencyMs": String(message.int("connectLatencyMs") ?? 0),
      ])
      Task {
        guard state.requestID == id else { return }
        do {
          let budget = inFlightInputBudget
          let route = try await audio.start(
            mode: .fullDuplexCall,
            speaker: speaker,
            onDiagnostic: { [weak self] event, fields in
              Task { @MainActor [weak self] in
                guard let self, self.state.requestID == id else { return }
                self.recordDiagnostic(event, requestID: id, fields: fields)
              }
            },
            onFailure: { [weak self] reason in
              Task { @MainActor [weak self] in
                guard let self, self.state.requestID == id else { return }
                self.stop(error: reason)
              }
            }
          ) { [weak self] event in
            guard budget.wait(timeout: .now()) == .success else { return }
            Task { @MainActor in
              defer { budget.signal() }
              guard let self, self.state.requestID == id, self.state.capturesAudio,
                self.audioStarted, !self.isInterrupted
              else { return }
              self.outputLevel = self.textOnly ? 0 : self.audio.liveOutputLevel
              if self.muted {
                self.inputLevel = 0
                self.speakerBargeInFrames = 0
                return
              }
              self.inputLevel = event.observation.level
              // Local barge-in: immediately clear queued AI playback when user starts speaking,
              // while continuously uploading user audio so the provider interrupts cleanly.
              // On built-in speaker while AI audio is playing, require stronger sustained voice
              // energy so residual acoustic echo does not cut off the AI reply prematurely.
              if self.state.phase == .responding {
                let speakerPlaybackActive = self.audioRoute == .speaker && self.audio.liveOutputLevel > 0.025
                if speakerPlaybackActive {
                  if event.observation.level >= 0.16 {
                    self.speakerBargeInFrames += 1
                    if self.speakerBargeInFrames >= 4 {
                      self.speakerBargeInFrames = 0
                      self.audio.interruptPlayback()
                    }
                  } else {
                    self.speakerBargeInFrames = 0
                  }
                } else if event.observation.speechStarted {
                  self.speakerBargeInFrames = 0
                  self.audio.interruptPlayback()
                }
              } else {
                self.speakerBargeInFrames = 0
              }
              guard self.send?([
                "t": .string("brain_voice_input_audio"),
                "requestId": .string(id),
                "data": .binary(event.pcm16),
              ]) == true else {
                self.stop(error: "语音连接已断开。")
                return
              }
              if !self.sentFirstInputChunk {
                self.sentFirstInputChunk = true
                self.recordDiagnostic("first_input_chunk", requestID: id, fields: [
                  "bytes": String(event.pcm16.count),
                  "level": String(format: "%.3f", event.observation.level),
                ])
              }
              if self.activeWorkflow == .silent {
                if event.observation.isSpeaking || event.observation.speechStarted {
                  self.hasUncommittedSilentAudio = true
                }
                if event.observation.speechEnded && self.hasUncommittedSilentAudio {
                  self.commitCurrentUtterance()
                }
              }
            }
          }
          guard state.requestID == id else { return }
          audioRoute = route
          audioStarted = true
          _ = send?([
            "t": .string("brain_voice_presentation"),
            "requestId": .string(id),
            "presentation": .string("foreground"),
          ])
        } catch {
          if state.requestID == id {
            stop(error: error.localizedDescription)
          }
        }
      }

    case "brain_voice_transcript":
      let incoming = String((message.string("text") ?? "").suffix(4_000))
      if !incoming.isEmpty {
        transcript = incoming
        if state.phase == .responding {
          audio.interruptPlayback()
        }
      }

    case "brain_voice_text":
      let text = message.string("text") ?? ""
      if message.bool("final") == true {
        caption = String(text.suffix(8_000))
      } else {
        caption = String((caption + text).suffix(8_000))
      }

    case "brain_voice_output_audio":
      let sampleRate = message.int("sampleRate") ?? 24_000
      guard audioStarted, !textOnly,
        let data = message.data("data"),
        sampleRate == 24_000
      else { return }
      audio.enqueuePlayback(data) { [weak self] in
        Task { @MainActor in
          guard let self, self.state.requestID == id else { return }
          self.audio.interruptPlayback()
        }
      }

    case "brain_voice_status":
      switch message.string("status") {
      case "responding":
        caption = ""
        activeToolSummary = nil
        speakerBargeInFrames = 0
        state.update(.responding, for: id)
      case "listening":
        activeToolSummary = nil
        speakerBargeInFrames = 0
        state.update(.listening, for: id)
      case "tool":
        activeToolSummary = message.string("toolSummary") ?? message.string("toolName")
        state.update(.tool, for: id)
      case "echo":
        break
      case "notification":
        if let summary = message.string("toolSummary"), !summary.isEmpty {
          caption = summary
        }
      default:
        break
      }

    case "brain_voice_error":
      stop(error: message.string("error") ?? "语音通话异常中断。")

    case "brain_voice_stopped":
      stop()

    default:
      break
    }
  }

  /// Finalizes the current silent-call utterance segment (`brain_voice_commit`).
  func commitCurrentUtterance() {
    guard let id = state.requestID, activeWorkflow == .silent else { return }
    hasUncommittedSilentAudio = false
    _ = send?([
      "t": .string("brain_voice_commit"),
      "requestId": .string(id),
    ])
  }

  /// Explicit user barge-in / cancel current spoken response without hanging up the call.
  func cancelCurrentResponse() {
    guard let id = state.requestID else { return }
    audio.interruptPlayback()
    _ = send?([
      "t": .string("brain_voice_cancel"),
      "requestId": .string(id),
    ])
  }

  func toggleMute() {
    muted.toggle()
    if muted {
      inputLevel = 0
      speakerBargeInFrames = 0
    }
  }

  func toggleSpeaker() {
    guard isActive else { return }
    let id = state.requestID
    let targetSpeaker = !speaker
    Task {
      do {
        let route = try await audio.setSpeaker(targetSpeaker)
        guard state.requestID == id else { return }
        speaker = targetSpeaker
        audioRoute = route
        UserDefaults.standard.set(targetSpeaker, forKey: "voice.speaker")
      } catch {
        if state.requestID == id {
          self.error = error.localizedDescription
        }
      }
    }
  }

  func setTextOnly(_ enabled: Bool) {
    textOnly = enabled
    guard let id = state.requestID else { return }
    if enabled {
      audio.interruptPlayback()
      outputLevel = 0
    }
    _ = send?([
      "t": .string("brain_voice_output_mode"),
      "requestId": .string(id),
      "outputMode": .string(enabled ? "text" : "voice"),
    ])
  }

  func stop(error: String? = nil) {
    guard state.phase != .idle, state.phase != .stopping else { return }
    let id = state.stop()
    audioStarted = false
    muted = true
    inputLevel = 0
    outputLevel = 0
    callStartedAt = nil
    isInterrupted = false
    hasUncommittedSilentAudio = false
    sentFirstInputChunk = false
    speakerBargeInFrames = 0
    activeToolSummary = nil
    UIApplication.shared.isIdleTimerDisabled = false
    if let error { self.error = error }
    timeout?.cancel()
    timeout = nil
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    if let id {
      recordDiagnostic("call_stopped", requestID: id, fields: [
        "reason": error == nil ? "hangup" : "error",
      ])
      _ = send?(["t": .string("brain_voice_stop"), "requestId": .string(id)])
    }
    Task {
      await audio.stop()
      state.didStop()
    }
  }

  private func recordDiagnostic(_ event: String, requestID: String, fields: [String: String]) {
    var payload: [String: MessagePackValue] = [
      "t": .string("brain_voice_diagnostic"),
      "requestId": .string(requestID),
      "event": .string(event),
      "fields": .map(fields.mapValues(MessagePackValue.string)),
    ]
    if let activeProviderName, ["bailian", "volcengine"].contains(activeProviderName) {
      payload["provider"] = .string(activeProviderName)
    }
    _ = send?(payload)
  }

  private func observeAudioSession() {
    let center = NotificationCenter.default
    observers.append(
      center.addObserver(
        forName: AVAudioSession.mediaServicesWereResetNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in self?.stop(error: "系统音频服务已重置，请重新接通通话。") }
      })

    observers.append(
      center.addObserver(
        forName: AVAudioSession.interruptionNotification,
        object: nil,
        queue: .main
      ) { [weak self] note in
        guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: rawType)
        else { return }
        Task { @MainActor [weak self] in
          guard let self, self.isActive else { return }
          switch type {
          case .began:
            self.isInterrupted = true
            self.inputLevel = 0
            self.outputLevel = 0
            self.audio.interruptPlayback()
          case .ended:
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if options.contains(.shouldResume) {
              let resumed = await self.audio.resumeAfterInterruption(speaker: self.speaker)
              self.isInterrupted = !resumed
              if !resumed {
                self.stop(error: "通话中断后未能自动恢复音频通道。")
              } else {
                self.audioRoute = self.audio.currentRoute()
              }
            } else {
              self.stop(error: "通话被其他音频应用打断。")
            }
          @unknown default:
            break
          }
        }
      })

    observers.append(
      center.addObserver(
        forName: AVAudioSession.routeChangeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self, self.isActive else { return }
          let route = self.audio.currentRoute()
          self.audioRoute = route
          if case .speaker = route {
            self.speaker = true
          } else if case .earpiece = route {
            self.speaker = false
          }
        }
      })
  }
}
