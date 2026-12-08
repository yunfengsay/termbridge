import Foundation
import XCTest
@testable import Termbridge

final class VoiceCallEngineTests: XCTestCase {
  func testPCM16CaptureResamplerDownsamples48kAndPreservesSignal() {
    var resampler = PCM16CaptureResampler()
    let sampleRate = 48_000.0
    let frameCount = 4_800  // 100 ms @ 48 kHz -> 1600 samples @ 16 kHz -> 3200 bytes
    var sine = [Float](repeating: 0, count: frameCount)
    for i in 0..<frameCount {
      sine[i] = 0.5 * sin(2.0 * Float.pi * 440.0 * Float(i) / Float(sampleRate))
    }

    let chunks = resampler.process(monoSamples: sine, inputSampleRate: sampleRate, chunkBytes: 1_280)
    // 3200 bytes / 1280 = 2 full chunks (2560 bytes), 640 bytes remaining in buffer
    XCTAssertEqual(chunks.count, 2)
    XCTAssertTrue(chunks.allSatisfy { $0.count == 1_280 })

    let level = VoiceSpeechActivityDetector.normalizedLevel(pcm16LittleEndian: chunks[0])
    // 0.5 peak sine -> ~0.353 RMS -> clamped near 1.0 by normalizedLevel(rms * 3.5)
    XCTAssertGreaterThan(level, 0.7)

    let tail = resampler.flush()
    XCTAssertEqual(tail?.count, 640)
  }

  func testPCM16CaptureResamplerHandles44100And24000And16000Rates() {
    for rate in [44_100.0, 24_000.0, 16_000.0, 8_000.0] {
      var resampler = PCM16CaptureResampler()
      let samples = [Float](repeating: 0.25, count: Int(rate * 0.12))  // 120 ms
      let chunks = resampler.process(monoSamples: samples, inputSampleRate: rate)
      XCTAssertFalse(chunks.isEmpty, "Expected chunks at \(rate) Hz")
      for chunk in chunks {
        XCTAssertEqual(chunk.count % 2, 0)
        XCTAssertLessThanOrEqual(chunk.count, PCM16CaptureResampler.maxChunkBytes)
      }
      let level = VoiceSpeechActivityDetector.normalizedLevel(pcm16LittleEndian: chunks[0])
      XCTAssertGreaterThan(level, 0.6, "DC/speech amplitude should be preserved at \(rate) Hz")
    }
  }

  func testVPIO9ChannelExtractionNeverAttenuatesPrimarySpeechChannel() {
    let frameCount = 256
    let speech = [Float](repeating: 0.4, count: frameCount)
    let silent = [Float](repeating: 0.0, count: frameCount)

    // Case 1: iPhone Pro 9-channel VPIO where channel 0 has voice and channels 1..8 are silent.
    let extractedPrimary: [Float] = speech.withUnsafeBufferPointer { sPtr in
      silent.withUnsafeBufferPointer { zPtr in
        let ptrs: [UnsafePointer<Float>] = [sPtr.baseAddress!] + Array(repeating: zPtr.baseAddress!, count: 8)
        return PCM16CaptureResampler.extractMonoFloat32(channels: ptrs, frameCount: frameCount)
      }
    }
    XCTAssertEqual(extractedPrimary.count, frameCount)
    XCTAssertEqual(extractedPrimary[0], 0.4, accuracy: 0.0001)

    // Case 2: If channel 0 is silent and channel 3 carries speech, pick the active channel.
    let extractedFallback: [Float] = speech.withUnsafeBufferPointer { sPtr in
      silent.withUnsafeBufferPointer { zPtr in
        let ptrs: [UnsafePointer<Float>] = [
          zPtr.baseAddress!, zPtr.baseAddress!, zPtr.baseAddress!, sPtr.baseAddress!,
          zPtr.baseAddress!, zPtr.baseAddress!, zPtr.baseAddress!, zPtr.baseAddress!,
          zPtr.baseAddress!,
        ]
        return PCM16CaptureResampler.extractMonoFloat32(channels: ptrs, frameCount: frameCount)
      }
    }
    XCTAssertEqual(extractedFallback[0], 0.4, accuracy: 0.0001)
  }

  func testPlaybackRingBufferTracksRealTimeOutputLevelAndClearsOnBargeIn() {
    let ring = NonBlockingPCMRingBuffer(capacity: 4_096)
    XCTAssertEqual(ring.currentPlaybackLevel, 0)

    XCTAssertTrue(ring.writeSamples(Array(repeating: 8_192, count: 512)))
    var rendered = [Float](repeating: 0, count: 512)
    let read = rendered.withUnsafeMutableBufferPointer { ptr in
      ring.readNonBlocking(into: ptr.baseAddress!, frameCount: 512)
    }
    XCTAssertEqual(read, 512)
    XCTAssertGreaterThan(ring.currentPlaybackLevel, 0.5)

    // Reading empty ring resets output level smoothly to 0
    _ = rendered.withUnsafeMutableBufferPointer { ptr in
      ring.readNonBlocking(into: ptr.baseAddress!, frameCount: 512)
    }
    XCTAssertEqual(ring.currentPlaybackLevel, 0)

    // Writing again and flushing via clear() resets level immediately
    XCTAssertTrue(ring.writeSamples(Array(repeating: 12_000, count: 256)))
    _ = rendered.withUnsafeMutableBufferPointer { ptr in
      ring.readNonBlocking(into: ptr.baseAddress!, frameCount: 256)
    }
    XCTAssertGreaterThan(ring.currentPlaybackLevel, 0.7)
    ring.clear()
    XCTAssertEqual(ring.currentPlaybackLevel, 0)
  }

  func testVoiceAuraDynamicsAmplifiesNormalSpeechAndTracksTransients() {
    // Sub-floor background noise maps cleanly to 0
    XCTAssertEqual(VoiceAuraDynamics.amplify(0.005), 0, accuracy: 0.0001)
    // Conversational speech drives vivid visual response well before clipping
    let conversational = VoiceAuraDynamics.amplify(0.11)
    XCTAssertGreaterThan(conversational, 0.5)
    XCTAssertLessThan(conversational, 1.0)
    // Sudden syllable onset produces a strong rhythm transient
    let rhythm = VoiceAuraDynamics.rhythmTarget(previous: 0.05, current: 0.45)
    XCTAssertGreaterThan(rhythm, 0.8)
  }

  func testVoiceAuraFrameStateAdvancesSmoothlyAcrossModes() {
    var frameState = VoiceAuraFrameState(initialPhase: 1.0)
    let idle = frameState.step(timestamp: 10.0, rawLevel: 0.0, mode: .idle)
    XCTAssertGreaterThan(idle.energy, 0.02)
    XCTAssertEqual(idle.modeTint, 0.0)

    let speaking = frameState.step(timestamp: 10.016, rawLevel: 0.35, mode: .speaking)
    XCTAssertGreaterThan(speaking.energy, idle.energy)
    XCTAssertGreaterThan(speaking.phase, idle.phase)
    XCTAssertEqual(speaking.modeTint, 1.0)

    let muted = frameState.step(timestamp: 10.032, rawLevel: 0.8, mode: .muted)
    XCTAssertEqual(muted.modeTint, 3.0)
    // Raw mic level is ignored while muted so level begins decaying
    XCTAssertLessThan(muted.energy, speaking.energy + 0.01)

    let lowOffset = VoiceRingDynamics.deformationAmplitude(energy: 0.0)
    let highOffset = VoiceRingDynamics.deformationAmplitude(energy: 0.9)
    XCTAssertGreaterThan(highOffset, lowOffset * 4.0)
  }
}
