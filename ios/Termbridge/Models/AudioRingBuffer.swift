import Foundation
import os

/// Fixed-capacity PCM16 ring buffer designed for real-time audio render callbacks.
///
/// The audio render thread reads via `readNonBlocking(into:frameCount:)` using
/// `os_unfair_lock_trylock`, guaranteeing zero blocking, zero heap allocations,
/// and zero Objective-C/Swift runtime calls on the real-time render thread.
final class NonBlockingPCMRingBuffer: @unchecked Sendable {
  let capacity: Int
  private let storage: UnsafeMutablePointer<Int16>
  private var readIndex: Int = 0
  private var writeIndex: Int = 0
  private var count: Int = 0
  private var lastReadLevel: Float = 0
  private var lock = os_unfair_lock_s()

  init(capacity: Int = 240_000) {
    let safeCapacity = max(1024, capacity)
    self.capacity = safeCapacity
    self.storage = UnsafeMutablePointer<Int16>.allocate(capacity: safeCapacity)
    self.storage.initialize(repeating: 0, count: safeCapacity)
  }

  deinit {
    storage.deinitialize(count: capacity)
    storage.deallocate()
  }

  var availableSamples: Int {
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return count
  }

  /// Normalized RMS amplitude (`0...1`) of the most recently rendered playback frames.
  var currentPlaybackLevel: Float {
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return lastReadLevel
  }

  /// Appends little-endian PCM16 bytes from the network/audio queue.
  /// Returns `false` if appending would exceed capacity (backpressure signal).
  @discardableResult
  func writePCM16LittleEndian(_ data: Data) -> Bool {
    guard !data.isEmpty, data.count % 2 == 0 else { return false }
    let sampleCount = data.count / 2
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    guard count + sampleCount <= capacity else { return false }

    data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var remaining = sampleCount
      var srcOffset = 0
      while remaining > 0 {
        let contiguous = min(remaining, capacity - writeIndex)
        for i in 0..<contiguous {
          let sample = base.loadUnaligned(fromByteOffset: (srcOffset + i) * 2, as: Int16.self)
          storage[writeIndex + i] = Int16(littleEndian: sample)
        }
        writeIndex = (writeIndex + contiguous) % capacity
        srcOffset += contiguous
        remaining -= contiguous
      }
    }
    count += sampleCount
    return true
  }

  /// Appends host-endian Int16 samples (convenience for tests and DSP pipelines).
  @discardableResult
  func writeSamples(_ samples: [Int16]) -> Bool {
    guard !samples.isEmpty else { return true }
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    guard count + samples.count <= capacity else { return false }
    samples.withUnsafeBufferPointer { src in
      guard let base = src.baseAddress else { return }
      var remaining = samples.count
      var srcOffset = 0
      while remaining > 0 {
        let contiguous = min(remaining, capacity - writeIndex)
        storage.advanced(by: writeIndex).update(from: base.advanced(by: srcOffset), count: contiguous)
        writeIndex = (writeIndex + contiguous) % capacity
        srcOffset += contiguous
        remaining -= contiguous
      }
    }
    count += samples.count
    return true
  }

  /// Real-time render callback reader: NEVER blocks. If contended or empty, zero-fills remaining frames.
  @discardableResult
  func readNonBlocking(into output: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
    guard frameCount > 0 else { return 0 }
    guard os_unfair_lock_trylock(&lock) else {
      for i in 0..<frameCount { output[i] = 0 }
      return 0
    }
    let toRead = min(frameCount, count)
    var remaining = toRead
    var dstOffset = 0
    let scale: Float = 1.0 / 32768.0
    var sumSquares: Float = 0
    while remaining > 0 {
      let contiguous = min(remaining, capacity - readIndex)
      for i in 0..<contiguous {
        let sample = Float(storage[readIndex + i]) * scale
        output[dstOffset + i] = sample
        sumSquares += sample * sample
      }
      readIndex = (readIndex + contiguous) % capacity
      dstOffset += contiguous
      remaining -= contiguous
    }
    count -= toRead
    if toRead > 0 {
      let rms = sqrt(sumSquares / Float(toRead))
      lastReadLevel = min(1.0, rms * 3.8)
    } else {
      lastReadLevel = 0
    }
    os_unfair_lock_unlock(&lock)

    if toRead < frameCount {
      for i in toRead..<frameCount { output[i] = 0 }
    }
    return toRead
  }

  /// Instant barge-in flush: discards all queued playback audio without stopping the render graph.
  func clear() {
    os_unfair_lock_lock(&lock)
    readIndex = 0
    writeIndex = 0
    count = 0
    lastReadLevel = 0
    os_unfair_lock_unlock(&lock)
  }
}

/// Pure-Swift stateful audio capture downsampler to 16 kHz mono Int16 little-endian PCM.
///
/// Replaces `AVAudioConverter` on iOS Voice Processing IO taps where multi-channel (e.g. 9-channel
/// VPIO) or dynamically reconfigured bus formats can make `AVAudioConverter.convert` silently fail
/// with `OSStatus -50` / zero output frames.
struct PCM16CaptureResampler: Sendable {
  static let targetSampleRate: Double = 16_000
  static let defaultChunkBytes: Int = 1_280  // 40 ms @ 16 kHz mono PCM16
  static let maxChunkBytes: Int = 3_200      // 100 ms @ 16 kHz mono PCM16 (well below Host 64 KB cap)

  private var sourceSampleRate: Double = 0
  private var fractionalIndex: Double = 0
  private var carrySample: Float = 0
  private var hasCarry: Bool = false
  private var pendingBytes = Data()

  mutating func reset() {
    sourceSampleRate = 0
    fractionalIndex = 0
    carrySample = 0
    hasCarry = false
    pendingBytes.removeAll(keepingCapacity: true)
  }

  /// Extracts a single mono Float32 array from 1..N non-interleaved input channels.
  ///
  /// - 1 channel: returns channel 0 directly.
  /// - 2 channels: averages L/R unless one channel is completely silent (avoids halving mono-in-stereo).
  /// - >2 channels (iPhone Pro VPIO 9-channel bus): selects channel 0 directly (or the first active
  ///   channel if channel 0 is silent) so silent auxiliary VPIO channels never attenuate speech.
  static func extractMonoFloat32(
    channels: [UnsafePointer<Float>],
    frameCount: Int
  ) -> [Float] {
    guard frameCount > 0, !channels.isEmpty else { return [] }
    if channels.count == 1 {
      return Array(UnsafeBufferPointer(start: channels[0], count: frameCount))
    }
    if channels.count == 2 {
      let c0 = channels[0]
      let c1 = channels[1]
      var c0Energy: Float = 0
      var c1Energy: Float = 0
      let probeStep = max(1, frameCount / 32)
      var idx = 0
      while idx < frameCount {
        c0Energy += abs(c0[idx])
        c1Energy += abs(c1[idx])
        idx += probeStep
      }
      if c0Energy > 1e-6 && c1Energy <= 1e-6 {
        return Array(UnsafeBufferPointer(start: c0, count: frameCount))
      }
      if c1Energy > 1e-6 && c0Energy <= 1e-6 {
        return Array(UnsafeBufferPointer(start: c1, count: frameCount))
      }
      var mono = [Float](repeating: 0, count: frameCount)
      for i in 0..<frameCount {
        mono[i] = (c0[i] + c1[i]) * 0.5
      }
      return mono
    }

    // Multi-channel VPIO (>2 channels): prefer channel 0 if active, else highest-energy channel.
    var chosenIndex = 0
    var bestEnergy: Float = 0
    let probeStep = max(1, frameCount / 32)
    for (chIdx, ptr) in channels.enumerated() {
      var energy: Float = 0
      var i = 0
      while i < frameCount {
        energy += abs(ptr[i])
        i += probeStep
      }
      if chIdx == 0 && energy > 1e-6 {
        chosenIndex = 0
        break
      }
      if energy > bestEnergy {
        bestEnergy = energy
        chosenIndex = chIdx
      }
    }
    return Array(UnsafeBufferPointer(start: channels[chosenIndex], count: frameCount))
  }

  /// Extracts mono Float32 from interleaved Float32 samples.
  static func extractMonoInterleavedFloat32(
    _ pointer: UnsafePointer<Float>,
    frameCount: Int,
    channelCount: Int
  ) -> [Float] {
    guard frameCount > 0, channelCount > 0 else { return [] }
    if channelCount == 1 {
      return Array(UnsafeBufferPointer(start: pointer, count: frameCount))
    }
    var mono = [Float](repeating: 0, count: frameCount)
    if channelCount == 2 {
      for i in 0..<frameCount {
        mono[i] = (pointer[i * 2] + pointer[i * 2 + 1]) * 0.5
      }
    } else {
      for i in 0..<frameCount {
        mono[i] = pointer[i * channelCount]
      }
    }
    return mono
  }

  /// Extracts mono Float32 from Int16 samples (interleaved or planar channel 0).
  static func extractMonoInt16(
    _ pointer: UnsafePointer<Int16>,
    frameCount: Int,
    stride: Int = 1
  ) -> [Float] {
    guard frameCount > 0, stride > 0 else { return [] }
    let scale: Float = 1.0 / 32768.0
    var mono = [Float](repeating: 0, count: frameCount)
    for i in 0..<frameCount {
      mono[i] = Float(pointer[i * stride]) * scale
    }
    return mono
  }

  /// Appends mono Float32 samples at `inputSampleRate` and returns zero or more bounded
  /// 16 kHz mono Int16 little-endian PCM chunks ready for wire transmission.
  mutating func process(
    monoSamples: [Float],
    inputSampleRate: Double,
    chunkBytes: Int = PCM16CaptureResampler.defaultChunkBytes
  ) -> [Data] {
    guard !monoSamples.isEmpty, inputSampleRate >= 8_000, inputSampleRate <= 192_000 else {
      return []
    }
    if abs(sourceSampleRate - inputSampleRate) > 1.0 {
      sourceSampleRate = inputSampleRate
      fractionalIndex = 0
      hasCarry = false
    }

    let step = inputSampleRate / Self.targetSampleRate
    let count = monoSamples.count
    var outSamples: [Int16] = []
    outSamples.reserveCapacity(Int(ceil(Double(count) / step)) + 2)

    if abs(step - 1.0) < 0.001 {
      // Exact 16 kHz pass-through.
      for sample in monoSamples {
        outSamples.append(Self.floatToPCM16(sample))
      }
      fractionalIndex = 0
    } else if step >= 1.5 {
      // Downsampling (e.g. 48k -> 16k, 44.1k -> 16k, 24k -> 16k):
      // Boxcar anti-aliasing average across the decimation window prevents high-frequency foldback.
      var pos = fractionalIndex
      let halfWindow = step * 0.5
      while pos < Double(count) {
        let startF = pos - halfWindow
        let endF = pos + halfWindow
        let startIdx = max(0, Int(floor(startF)))
        let endIdx = min(count - 1, Int(ceil(endF)))
        var acc: Float = 0
        var weightSum: Float = 0
        if startF < 0 && hasCarry {
          let w = Float(min(0.0, endF) - startF)
          if w > 0 {
            acc += carrySample * w
            weightSum += w
          }
        }
        if startIdx <= endIdx {
          for i in startIdx...endIdx {
            let lo = max(Double(i), startF)
            let hi = min(Double(i + 1), endF)
            let w = Float(max(0.0, hi - lo))
            if w > 0 {
              acc += monoSamples[i] * w
              weightSum += w
            }
          }
        }
        let averaged = weightSum > 0 ? (acc / weightSum) : monoSamples[min(count - 1, max(0, Int(pos)))]
        outSamples.append(Self.floatToPCM16(averaged))
        pos += step
      }
      fractionalIndex = pos - Double(count)
    } else {
      // Mild resampling / upsampling (e.g. 8k -> 16k, 12k -> 16k): continuous linear interpolation.
      var pos = fractionalIndex
      while pos < Double(count) {
        let idx = Int(floor(pos))
        let frac = Float(pos - Double(idx))
        let s0: Float = idx < 0 ? (hasCarry ? carrySample : monoSamples[0]) : monoSamples[idx]
        let s1: Float = (idx + 1) < count ? monoSamples[idx + 1] : monoSamples[count - 1]
        outSamples.append(Self.floatToPCM16(s0 + (s1 - s0) * frac))
        pos += step
      }
      fractionalIndex = pos - Double(count)
    }

    carrySample = monoSamples[count - 1]
    hasCarry = true

    guard !outSamples.isEmpty else { return [] }
    pendingBytes.reserveCapacity(pendingBytes.count + outSamples.count * 2)
    for sample in outSamples {
      var le = sample.littleEndian
      withUnsafeBytes(of: &le) { pendingBytes.append(contentsOf: $0) }
    }

    let boundedChunk = min(Self.maxChunkBytes, max(320, chunkBytes - (chunkBytes % 2)))
    var chunks: [Data] = []
    while pendingBytes.count >= boundedChunk {
      chunks.append(Data(pendingBytes.prefix(boundedChunk)))
      pendingBytes.removeFirst(boundedChunk)
    }
    return chunks
  }

  /// Flushes any buffered tail bytes (useful on utterance end / stop).
  mutating func flush() -> Data? {
    guard pendingBytes.count >= 2 else {
      pendingBytes.removeAll(keepingCapacity: true)
      return nil
    }
    let evenCount = pendingBytes.count - (pendingBytes.count % 2)
    let tail = Data(pendingBytes.prefix(evenCount))
    pendingBytes.removeAll(keepingCapacity: true)
    return tail
  }

  private static func floatToPCM16(_ sample: Float) -> Int16 {
    if !sample.isFinite { return 0 }
    let clamped = min(1.0, max(-1.0, sample))
    let scaled = clamped * 32767.0
    return Int16(scaled.rounded())
  }
}

/// Lightweight RMS voice activity detector used for:
/// 1. Live waveform meter levels (`0...1`)
/// 2. Immediate local barge-in detection while AI audio is playing
/// 3. Utterance-end pause detection (`brain_voice_commit` / `brain_transcribe_commit`)
struct VoiceSpeechActivityDetector: Sendable {
  struct Observation: Equatable, Sendable {
    let level: Float
    let speechStarted: Bool
    let speechEnded: Bool
    let isSpeaking: Bool
  }

  private let speechThreshold: Float
  private let bargeInFramesRequired: Int
  private let silenceDurationSeconds: TimeInterval
  private var activeSpeechFrames = 0
  private var isCurrentlySpeaking = false
  private var lastSpeechTimestamp: TimeInterval = 0

  init(
    speechThreshold: Float = 0.045,
    bargeInFramesRequired: Int = 3,
    silenceDurationSeconds: TimeInterval = 0.95
  ) {
    self.speechThreshold = speechThreshold
    self.bargeInFramesRequired = max(1, bargeInFramesRequired)
    self.silenceDurationSeconds = max(0.25, silenceDurationSeconds)
  }

  static func normalizedLevel(pcm16LittleEndian data: Data) -> Float {
    let sampleCount = data.count / 2
    guard sampleCount > 0 else { return 0 }
    var sumSquares: Double = 0
    data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      for i in 0..<sampleCount {
        let sample = Float(Int16(littleEndian: base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768.0
        sumSquares += Double(sample * sample)
      }
    }
    let rms = sqrt(sumSquares / Double(sampleCount))
    return Float(min(1.0, rms * 3.5))
  }

  mutating func observe(
    level: Float,
    at timestamp: TimeInterval,
    thresholdOverride: Float? = nil,
    bargeInFramesOverride: Int? = nil
  ) -> Observation {
    let clamped = min(1.0, max(0.0, level))
    let threshold = thresholdOverride ?? speechThreshold
    let requiredFrames = max(1, bargeInFramesOverride ?? bargeInFramesRequired)
    var speechStarted = false
    var speechEnded = false

    if clamped >= threshold {
      activeSpeechFrames += 1
      lastSpeechTimestamp = timestamp
      if !isCurrentlySpeaking && activeSpeechFrames >= requiredFrames {
        isCurrentlySpeaking = true
        speechStarted = true
      }
    } else {
      activeSpeechFrames = 0
      if isCurrentlySpeaking && (timestamp - lastSpeechTimestamp) >= silenceDurationSeconds {
        isCurrentlySpeaking = false
        speechEnded = true
      }
    }

    return Observation(
      level: clamped,
      speechStarted: speechStarted,
      speechEnded: speechEnded,
      isSpeaking: isCurrentlySpeaking
    )
  }

  mutating func reset() {
    activeSpeechFrames = 0
    isCurrentlySpeaking = false
    lastSpeechTimestamp = 0
  }
}
