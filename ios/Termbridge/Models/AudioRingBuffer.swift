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
    while remaining > 0 {
      let contiguous = min(remaining, capacity - readIndex)
      for i in 0..<contiguous {
        output[dstOffset + i] = Float(storage[readIndex + i]) * scale
      }
      readIndex = (readIndex + contiguous) % capacity
      dstOffset += contiguous
      remaining -= contiguous
    }
    count -= toRead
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
    os_unfair_lock_unlock(&lock)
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

  mutating func observe(level: Float, at timestamp: TimeInterval) -> Observation {
    let clamped = min(1.0, max(0.0, level))
    var speechStarted = false
    var speechEnded = false

    if clamped >= speechThreshold {
      activeSpeechFrames += 1
      lastSpeechTimestamp = timestamp
      if !isCurrentlySpeaking && activeSpeechFrames >= bargeInFramesRequired {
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
