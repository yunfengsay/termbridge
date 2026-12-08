import AVFoundation
import Foundation
import os

/// Full-duplex voice call & dictation audio engine.
///
/// Key invariants:
/// - Output playback uses `AVAudioSourceNode` backed by `NonBlockingPCMRingBuffer` so the
///   CoreAudio render callback NEVER blocks, locks, or allocates heap memory.
/// - Input capture installs a native bus tap (`format: nil`) and resamples via pure-Swift
///   `PCM16CaptureResampler` to 16 kHz mono little-endian PCM16, avoiding iOS VPIO multi-channel
///   (e.g. 9-channel iPhone Pro) `AVAudioConverter` silent failures.
/// - Observes `AVAudioEngineConfigurationChange` to recover seamlessly across route transitions,
///   and runs a capture stall watchdog that automatically falls back from explicit VPIO to
///   `AVAudioSession` `.voiceChat` AEC if hardware VPIO fails to deliver tap frames.
final class CallAudioEngine: @unchecked Sendable {
  enum Mode: Equatable {
    case fullDuplexCall
    case captureOnlyDictation
  }

  struct InputEvent {
    let pcm16: Data
    let observation: VoiceSpeechActivityDetector.Observation
  }

  typealias DiagnosticCallback = @Sendable (String, [String: String]) -> Void
  typealias FailureCallback = @Sendable (String) -> Void

  enum AudioError: LocalizedError {
    case unavailable
    var errorDescription: String? { "麦克风或音频通道当前不可用。" }
  }

  private let queue = DispatchQueue(label: "com.termbridge.ios.call-audio", qos: .userInitiated)
  private let captureQueue = DispatchQueue(label: "com.termbridge.ios.call-capture", qos: .userInitiated)
  private let playbackRing = NonBlockingPCMRingBuffer(capacity: 240_000)  // 10s @ 24 kHz mono
  private let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!

  private var engine: AVAudioEngine?
  private var sourceNode: AVAudioSourceNode?
  private var configObserver: NSObjectProtocol?
  private var watchdogWork: DispatchWorkItem?
  private var hasInputTap = false
  private var ownsSession = false
  private var isStarted = false
  private var currentMode: Mode = .fullDuplexCall
  private var currentSpeaker = false
  private var usingVoiceProcessing = true
  private var hasAttemptedVPIOFallback = false
  private var onInputCallback: ((InputEvent) -> Void)?
  private var onDiagnosticCallback: DiagnosticCallback?
  private var onFailureCallback: FailureCallback?

  // Protected by captureQueue / generation checks
  private var resampler = PCM16CaptureResampler()
  private var detector = VoiceSpeechActivityDetector()

  // Lock-protected atomic state shared across audio tap, queue, and 120 Hz UI display link
  private var stateLock = os_unfair_lock_s()
  private var activeGeneration: UInt64 = 0
  private var receivedAnyTap = false
  private var _liveInputLevel: Float = 0

  /// Lock-safe live microphone level (`0...1`) readable from 60/120 Hz render loops.
  var liveInputLevel: Float {
    os_unfair_lock_lock(&stateLock)
    defer { os_unfair_lock_unlock(&stateLock) }
    return _liveInputLevel
  }

  /// Lock-safe live AI playback level (`0...1`) readable from 60/120 Hz render loops.
  var liveOutputLevel: Float {
    playbackRing.currentPlaybackLevel
  }

  var hasQueuedPlayback: Bool {
    playbackRing.availableSamples > 0
  }

  func start(
    mode: Mode,
    speaker: Bool,
    onDiagnostic: DiagnosticCallback? = nil,
    onFailure: FailureCallback? = nil,
    onInput: @escaping (InputEvent) -> Void
  ) async throws -> VoiceAudioRoute {
    try await withCheckedThrowingContinuation { done in
      queue.async {
        do {
          self.stopOnQueue()
          self.currentMode = mode
          self.currentSpeaker = speaker
          self.onInputCallback = onInput
          self.onDiagnosticCallback = onDiagnostic
          self.onFailureCallback = onFailure
          self.hasAttemptedVPIOFallback = false

          let session = AVAudioSession.sharedInstance()
          let categoryOptions = Self.voiceCategoryOptions(defaultToSpeaker: speaker)
          try session.setCategory(.playAndRecord, mode: .voiceChat, options: categoryOptions)
          try session.setPreferredSampleRate(48_000)
          try session.setPreferredIOBufferDuration(0.02)
          try session.setActive(true)
          self.ownsSession = true

          // Respect active Bluetooth/wired headsets; only override built-in earpiece <-> speaker.
          if !Self.detectRoute(from: session.currentRoute).isExternalAccessory {
            try? session.overrideOutputAudioPort(speaker ? .speaker : .none)
          }

          let generation = self.bumpGenerationLocked()
          try self.buildAndStartEngineOnQueue(
            mode: mode,
            preferVoiceProcessing: true,
            generation: generation
          )
          self.isStarted = true
          let route = Self.detectRoute(from: session.currentRoute)
          self.armStallWatchdogOnQueue(generation: generation, delaySeconds: 1.6)
          done.resume(returning: route)
        } catch {
          self.stopOnQueue()
          done.resume(throwing: error)
        }
      }
    }
  }

  /// Enqueues 24 kHz mono little-endian PCM16 audio into the non-blocking playback ring buffer.
  func enqueuePlayback(_ data: Data, onOverflow: @escaping () -> Void) {
    guard !data.isEmpty, data.count % 2 == 0, data.count <= 480_000 else {
      onOverflow()
      return
    }
    queue.async {
      guard self.engine?.isRunning == true, self.sourceNode != nil else { return }
      if !self.playbackRing.writePCM16LittleEndian(data) {
        onOverflow()
      }
    }
  }

  /// Instant barge-in flush: clears the playback ring buffer immediately without tearing down audio.
  func interruptPlayback() {
    playbackRing.clear()
  }

  func setSpeaker(_ enabled: Bool) async throws -> VoiceAudioRoute {
    try await withCheckedThrowingContinuation { done in
      queue.async {
        do {
          guard self.engine != nil else { throw AudioError.unavailable }
          self.currentSpeaker = enabled
          let session = AVAudioSession.sharedInstance()
          try session.overrideOutputAudioPort(enabled ? .speaker : .none)
          done.resume(returning: Self.detectRoute(from: session.currentRoute))
        } catch {
          done.resume(throwing: error)
        }
      }
    }
  }

  func resumeAfterInterruption(speaker: Bool) async -> Bool {
    await withCheckedContinuation { done in
      queue.async {
        guard self.isStarted else {
          done.resume(returning: false)
          return
        }
        self.currentSpeaker = speaker
        do {
          let session = AVAudioSession.sharedInstance()
          try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: Self.voiceCategoryOptions(defaultToSpeaker: speaker)
          )
          try session.setActive(true)
          if !Self.detectRoute(from: session.currentRoute).isExternalAccessory {
            try? session.overrideOutputAudioPort(speaker ? .speaker : .none)
          }
          let generation = self.bumpGenerationLocked()
          try self.buildAndStartEngineOnQueue(
            mode: self.currentMode,
            preferVoiceProcessing: self.usingVoiceProcessing,
            generation: generation
          )
          self.armStallWatchdogOnQueue(generation: generation, delaySeconds: 1.8)
          done.resume(returning: true)
        } catch {
          done.resume(returning: false)
        }
      }
    }
  }

  func currentRoute() -> VoiceAudioRoute {
    Self.detectRoute(from: AVAudioSession.sharedInstance().currentRoute)
  }

  func stop() async {
    await withCheckedContinuation { done in
      queue.async {
        self.stopOnQueue()
        done.resume()
      }
    }
  }

  // MARK: - Engine Graph Construction & Recovery

  private func buildAndStartEngineOnQueue(
    mode: Mode,
    preferVoiceProcessing: Bool,
    generation: UInt64
  ) throws {
    teardownEngineOnQueue()
    captureQueue.sync {
      self.resampler.reset()
      self.detector.reset()
    }

    let engine = AVAudioEngine()
    self.engine = engine

    // Connect playback graph FIRST before enabling VPIO so input/output bus formats settle together.
    if mode == .fullDuplexCall {
      let ring = self.playbackRing
      let node = AVAudioSourceNode(format: self.outputFormat) { _, _, frameCount, audioBufferList -> OSStatus in
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        guard let first = abl.first, let mData = first.mData else { return noErr }
        let dst = mData.assumingMemoryBound(to: Float.self)
        ring.readNonBlocking(into: dst, frameCount: Int(frameCount))
        return noErr
      }
      self.sourceNode = node
      engine.attach(node)
      engine.connect(node, to: engine.mainMixerNode, format: self.outputFormat)
    }

    var vpEnabled = false
    if preferVoiceProcessing {
      do {
        try engine.inputNode.setVoiceProcessingEnabled(true)
        vpEnabled = true
      } catch {
        vpEnabled = false
      }
    }
    self.usingVoiceProcessing = vpEnabled

    let reportedFormat = engine.inputNode.outputFormat(forBus: 0)
    guard reportedFormat.sampleRate > 0, reportedFormat.channelCount > 0 else {
      throw AudioError.unavailable
    }

    let inputCallback = self.onInputCallback
    let diagnosticCallback = self.onDiagnosticCallback

    // Passing `format: nil` ensures CoreAudio delivers the exact active bus format (including
    // multi-channel iPhone Pro VPIO buses) without throwing format mismatch errors.
    engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
      guard let self else { return }
      let frameLength = Int(buffer.frameLength)
      guard frameLength > 0 else { return }
      let format = buffer.format
      let sampleRate = format.sampleRate
      let channelCount = Int(format.channelCount)
      guard sampleRate >= 8_000, channelCount > 0 else { return }

      let mono = Self.extractMonoSamples(from: buffer)
      guard !mono.isEmpty else { return }

      let isFirstBuffer = self.markTapReceivedIfCurrent(generation: generation)
      if isFirstBuffer {
        diagnosticCallback?(
          "first_input_buffer",
          [
            "sampleRate": String(Int(sampleRate.rounded())),
            "channelCount": String(channelCount),
            "frames": String(frameLength),
            "commonFormat": Self.commonFormatName(format.commonFormat),
            "interleaved": String(format.isInterleaved),
            "voiceProcessing": String(vpEnabled),
          ]
        )
      }

      self.captureQueue.async { [weak self] in
        guard let self, self.isCurrent(generation: generation) else { return }
        let chunks = self.resampler.process(monoSamples: mono, inputSampleRate: sampleRate)
        guard !chunks.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for chunk in chunks {
          guard self.isCurrent(generation: generation) else { return }
          let level = VoiceSpeechActivityDetector.normalizedLevel(pcm16LittleEndian: chunk)
          self.setLiveInputLevel(level)
          let observation = self.detector.observe(level: level, at: now)
          inputCallback?(InputEvent(pcm16: chunk, observation: observation))
        }
      }
    }
    self.hasInputTap = true

    // Observe hardware/route configuration changes that silently stop AVAudioEngine on iOS.
    self.configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: nil
    ) { [weak self] _ in
      guard let self else { return }
      self.queue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
        guard let self, self.isStarted, self.isCurrent(generation: generation) else { return }
        if self.engine?.isRunning == true { return }
        self.onDiagnosticCallback?(
          "audio_config_changed",
          [
            "voiceProcessing": String(self.usingVoiceProcessing),
            "route": self.currentRoute().label,
          ]
        )
        let nextGeneration = self.bumpGenerationLocked()
        do {
          let session = AVAudioSession.sharedInstance()
          if !Self.detectRoute(from: session.currentRoute).isExternalAccessory {
            try? session.overrideOutputAudioPort(self.currentSpeaker ? .speaker : .none)
          }
          try self.buildAndStartEngineOnQueue(
            mode: self.currentMode,
            preferVoiceProcessing: self.usingVoiceProcessing,
            generation: nextGeneration
          )
          self.armStallWatchdogOnQueue(generation: nextGeneration, delaySeconds: 1.8)
        } catch {
          self.onFailureCallback?("音频设备切换后未能恢复采集，请重新开始通话。")
        }
      }
    }

    engine.prepare()
    try engine.start()

    diagnosticCallback?(
      "audio_started",
      [
        "sampleRate": String(Int(reportedFormat.sampleRate.rounded())),
        "channelCount": String(reportedFormat.channelCount),
        "voiceProcessing": String(vpEnabled),
        "route": Self.detectRoute(from: AVAudioSession.sharedInstance().currentRoute).label,
      ]
    )
  }

  private func armStallWatchdogOnQueue(generation: UInt64, delaySeconds: TimeInterval) {
    watchdogWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.isStarted, self.isCurrent(generation: generation) else { return }
      guard !self.hasReceivedTapLocked() else { return }

      let format = self.engine?.inputNode.outputFormat(forBus: 0)
      let fields: [String: String] = [
        "voiceProcessing": String(self.usingVoiceProcessing),
        "engineRunning": String(self.engine?.isRunning == true),
        "sampleRate": String(Int((format?.sampleRate ?? 0).rounded())),
        "channelCount": String(format?.channelCount ?? 0),
        "route": self.currentRoute().label,
      ]

      if self.usingVoiceProcessing && !self.hasAttemptedVPIOFallback {
        self.hasAttemptedVPIOFallback = true
        self.onDiagnosticCallback?("audio_vpio_fallback", fields)
        let nextGeneration = self.bumpGenerationLocked()
        do {
          try self.buildAndStartEngineOnQueue(
            mode: self.currentMode,
            preferVoiceProcessing: false,
            generation: nextGeneration
          )
          self.armStallWatchdogOnQueue(generation: nextGeneration, delaySeconds: 2.0)
        } catch {
          self.onDiagnosticCallback?("audio_capture_stalled", fields)
          self.onFailureCallback?("麦克风采集启动失败，请重试。")
        }
      } else {
        self.onDiagnosticCallback?("audio_capture_stalled", fields)
        self.onFailureCallback?("未能采集到麦克风音频，请检查系统麦克风权限或音频设备后重试。")
      }
    }
    watchdogWork = work
    queue.asyncAfter(deadline: .now() + delaySeconds, execute: work)
  }

  private func teardownEngineOnQueue() {
    watchdogWork?.cancel()
    watchdogWork = nil
    if let configObserver {
      NotificationCenter.default.removeObserver(configObserver)
      self.configObserver = nil
    }
    if let engine {
      if hasInputTap {
        engine.inputNode.removeTap(onBus: 0)
      }
      engine.stop()
      if let sourceNode {
        engine.detach(sourceNode)
      }
    }
    engine = nil
    sourceNode = nil
    hasInputTap = false
  }

  private func stopOnQueue() {
    isStarted = false
    _ = bumpGenerationLocked()
    setLiveInputLevel(0)
    playbackRing.clear()
    teardownEngineOnQueue()
    onInputCallback = nil
    onDiagnosticCallback = nil
    onFailureCallback = nil
    captureQueue.sync {
      self.resampler.reset()
      self.detector.reset()
    }
    if ownsSession {
      let session = AVAudioSession.sharedInstance()
      try? session.overrideOutputAudioPort(.none)
      try? session.setActive(false, options: .notifyOthersOnDeactivation)
      ownsSession = false
    }
  }

  // MARK: - Lock Helpers

  private func bumpGenerationLocked() -> UInt64 {
    os_unfair_lock_lock(&stateLock)
    defer { os_unfair_lock_unlock(&stateLock) }
    activeGeneration &+= 1
    receivedAnyTap = false
    _liveInputLevel = 0
    return activeGeneration
  }

  private func isCurrent(generation: UInt64) -> Bool {
    os_unfair_lock_lock(&stateLock)
    defer { os_unfair_lock_unlock(&stateLock) }
    return activeGeneration == generation
  }

  private func markTapReceivedIfCurrent(generation: UInt64) -> Bool {
    os_unfair_lock_lock(&stateLock)
    defer { os_unfair_lock_unlock(&stateLock) }
    guard activeGeneration == generation else { return false }
    if receivedAnyTap { return false }
    receivedAnyTap = true
    return true
  }

  private func hasReceivedTapLocked() -> Bool {
    os_unfair_lock_lock(&stateLock)
    defer { os_unfair_lock_unlock(&stateLock) }
    return receivedAnyTap
  }

  private func setLiveInputLevel(_ level: Float) {
    os_unfair_lock_lock(&stateLock)
    _liveInputLevel = level
    os_unfair_lock_unlock(&stateLock)
  }

  // MARK: - Sample Extraction

  private static func extractMonoSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
    let frameCount = Int(buffer.frameLength)
    let format = buffer.format
    let channelCount = Int(format.channelCount)
    guard frameCount > 0, channelCount > 0 else { return [] }

    switch format.commonFormat {
    case .pcmFormatFloat32:
      if !format.isInterleaved, let channelData = buffer.floatChannelData {
        var channels: [UnsafePointer<Float>] = []
        channels.reserveCapacity(channelCount)
        for ch in 0..<channelCount {
          channels.append(UnsafePointer(channelData[ch]))
        }
        return PCM16CaptureResampler.extractMonoFloat32(channels: channels, frameCount: frameCount)
      }
      if format.isInterleaved,
        let raw = buffer.audioBufferList.pointee.mBuffers.mData
      {
        let ptr = UnsafePointer(raw.assumingMemoryBound(to: Float.self))
        return PCM16CaptureResampler.extractMonoInterleavedFloat32(
          ptr,
          frameCount: frameCount,
          channelCount: channelCount
        )
      }
      return []

    case .pcmFormatInt16:
      if !format.isInterleaved, let channelData = buffer.int16ChannelData {
        return PCM16CaptureResampler.extractMonoInt16(
          UnsafePointer(channelData[0]),
          frameCount: frameCount,
          stride: 1
        )
      }
      if format.isInterleaved,
        let raw = buffer.audioBufferList.pointee.mBuffers.mData
      {
        let ptr = UnsafePointer(raw.assumingMemoryBound(to: Int16.self))
        return PCM16CaptureResampler.extractMonoInt16(
          ptr,
          frameCount: frameCount,
          stride: channelCount
        )
      }
      return []

    default:
      return []
    }
  }

  private static func commonFormatName(_ format: AVAudioCommonFormat) -> String {
    switch format {
    case .pcmFormatFloat32: return "float32"
    case .pcmFormatFloat64: return "float64"
    case .pcmFormatInt16: return "int16"
    case .pcmFormatInt32: return "int32"
    default: return "other"
    }
  }

  private static func voiceCategoryOptions(defaultToSpeaker: Bool) -> AVAudioSession.CategoryOptions {
    // 0x4 is AVAudioSessionCategoryOptionAllowBluetooth / AllowBluetoothHFP across iOS 17–27.
    let hfpOption = AVAudioSession.CategoryOptions(rawValue: 0x4)
    var options: AVAudioSession.CategoryOptions = [hfpOption, .allowBluetoothA2DP]
    if defaultToSpeaker {
      options.insert(.defaultToSpeaker)
    }
    return options
  }

  static func detectRoute(from route: AVAudioSessionRouteDescription) -> VoiceAudioRoute {
    for output in route.outputs {
      switch output.portType {
      case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
        return .bluetooth(name: output.portName)
      case .headphones, .headsetMic, .usbAudio:
        return .wired(name: output.portName)
      case .builtInSpeaker:
        return .speaker
      case .builtInReceiver:
        return .earpiece
      default:
        continue
      }
    }
    return .earpiece
  }
}
