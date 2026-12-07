import AVFoundation
import Foundation

/// Full-duplex voice call & dictation audio engine.
///
/// Key invariants:
/// - Output playback uses `AVAudioSourceNode` backed by `NonBlockingPCMRingBuffer` so the
///   CoreAudio render callback NEVER blocks, locks, or allocates heap memory.
/// - Input capture runs Apple Voice Processing IO (AEC/AGC/NS) at 48 kHz and resamples to
///   16 kHz mono PCM16, delivering chunks on a bounded serial dispatch path without backpressure stalls.
/// - Supports Speaker, Earpiece, and Bluetooth HFP routing cleanly and resets route overrides on stop.
final class CallAudioEngine: @unchecked Sendable {
  enum Mode: Equatable {
    case fullDuplexCall
    case captureOnlyDictation
  }

  struct InputEvent {
    let pcm16: Data
    let observation: VoiceSpeechActivityDetector.Observation
  }

  enum AudioError: LocalizedError {
    case unavailable
    var errorDescription: String? { "麦克风或音频通道当前不可用。" }
  }

  private let queue = DispatchQueue(label: "com.termbridge.ios.call-audio", qos: .userInitiated)
  private let playbackRing = NonBlockingPCMRingBuffer(capacity: 240_000) // 10s @ 24 kHz mono
  private let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!

  private var engine: AVAudioEngine?
  private var sourceNode: AVAudioSourceNode?
  private var hasInputTap = false
  private var ownsSession = false
  private var detector = VoiceSpeechActivityDetector()

  func start(
    mode: Mode,
    speaker: Bool,
    onInput: @escaping (InputEvent) -> Void
  ) async throws -> VoiceAudioRoute {
    try await withCheckedThrowingContinuation { done in
      queue.async {
        do {
          self.stopOnQueue()
          self.detector.reset()
          self.playbackRing.clear()

          let session = AVAudioSession.sharedInstance()
          let categoryOptions: AVAudioSession.CategoryOptions = Self.voiceCategoryOptions
          try session.setCategory(.playAndRecord, mode: .voiceChat, options: categoryOptions)
          try session.setPreferredSampleRate(48_000)
          try session.setPreferredIOBufferDuration(0.02)
          try session.setActive(true)
          self.ownsSession = true

          // Respect active Bluetooth/wired headsets; only override built-in earpiece <-> speaker.
          if !Self.detectRoute(from: session.currentRoute).isExternalAccessory {
            try session.overrideOutputAudioPort(speaker ? .speaker : .none)
          }

          let engine = AVAudioEngine()
          self.engine = engine
          try engine.inputNode.setVoiceProcessingEnabled(true)

          let inputFormat = engine.inputNode.outputFormat(forBus: 0)
          guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
            let targetFormat = AVAudioFormat(
              commonFormat: .pcmFormatInt16,
              sampleRate: 16_000,
              channels: 1,
              interleaved: false
            ),
            let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
          else {
            throw AudioError.unavailable
          }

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

          engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let capacity = AVAudioFrameCount(
              ceil(Double(buffer.frameLength) * 16_000.0 / inputFormat.sampleRate) + 32
            )
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
              return
            }
            var supplied = false
            var convertError: NSError?
            let status = converter.convert(to: converted, error: &convertError) { _, outStatus in
              if supplied {
                outStatus.pointee = .noDataNow
                return nil
              }
              supplied = true
              outStatus.pointee = .haveData
              return buffer
            }
            guard status != .error, convertError == nil, converted.frameLength > 0,
              let samples = converted.int16ChannelData?[0]
            else { return }

            let data = Data(bytes: samples, count: Int(converted.frameLength) * 2)
            let level = VoiceSpeechActivityDetector.normalizedLevel(pcm16LittleEndian: data)
            let now = ProcessInfo.processInfo.systemUptime
            let observation = self.detector.observe(level: level, at: now)
            onInput(InputEvent(pcm16: data, observation: observation))
          }
          self.hasInputTap = true

          engine.prepare()
          try engine.start()
          done.resume(returning: Self.detectRoute(from: session.currentRoute))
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
        guard let engine = self.engine else {
          done.resume(returning: false)
          return
        }
        do {
          let session = AVAudioSession.sharedInstance()
          try session.setActive(true)
          if !Self.detectRoute(from: session.currentRoute).isExternalAccessory {
            try session.overrideOutputAudioPort(speaker ? .speaker : .none)
          }
          if !engine.isRunning {
            try engine.start()
          }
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

  private func stopOnQueue() {
    playbackRing.clear()
    detector.reset()
    if let engine {
      engine.stop()
      if hasInputTap {
        engine.inputNode.removeTap(onBus: 0)
      }
      if let sourceNode {
        engine.detach(sourceNode)
      }
    }
    engine = nil
    sourceNode = nil
    hasInputTap = false
    if ownsSession {
      let session = AVAudioSession.sharedInstance()
      try? session.overrideOutputAudioPort(.none)
      try? session.setActive(false, options: .notifyOthersOnDeactivation)
      ownsSession = false
    }
  }

  private static var voiceCategoryOptions: AVAudioSession.CategoryOptions {
    // 0x4 is AVAudioSessionCategoryOptionAllowBluetooth / AllowBluetoothHFP across iOS 17–26.
    let hfpOption = AVAudioSession.CategoryOptions(rawValue: 0x4)
    return [hfpOption, .allowBluetoothA2DP]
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
