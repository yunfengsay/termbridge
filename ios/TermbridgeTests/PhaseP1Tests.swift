import Foundation
import XCTest
@testable import Termbridge

final class PhaseP1Tests: XCTestCase {
  func testNonBlockingPCMRingBufferWrapAroundBargeInAndOverflow() {
    let ring = NonBlockingPCMRingBuffer(capacity: 1024)
    XCTAssertEqual(ring.availableSamples, 0)

    // Write 600 little-endian PCM16 samples
    var input = Data(capacity: 1200)
    for i in 0..<600 {
      var sample = Int16(truncatingIfNeeded: (i - 300) * 64).littleEndian
      withUnsafeBytes(of: &sample) { input.append(contentsOf: $0) }
    }
    XCTAssertTrue(ring.writePCM16LittleEndian(input))
    XCTAssertEqual(ring.availableSamples, 600)

    // Read 400 samples on render thread
    var out = [Float](repeating: -1, count: 400)
    let read1 = out.withUnsafeMutableBufferPointer { ptr in
      ring.readNonBlocking(into: ptr.baseAddress!, frameCount: 400)
    }
    XCTAssertEqual(read1, 400)
    XCTAssertEqual(ring.availableSamples, 200)
    XCTAssertEqual(out[0], Float(-300 * 64) / 32768.0, accuracy: 0.0001)

    // Write another 700 samples -> wraps around capacity 1024 (200 + 700 = 900)
    XCTAssertTrue(ring.writeSamples(Array(repeating: 16384, count: 700)))
    XCTAssertEqual(ring.availableSamples, 900)

    // Overflow rejects cleanly without mutating count
    XCTAssertFalse(ring.writeSamples(Array(repeating: 1, count: 200)))
    XCTAssertEqual(ring.availableSamples, 900)

    // Instant barge-in clear zeroes subsequent render output
    ring.clear()
    XCTAssertEqual(ring.availableSamples, 0)
    var silence = [Float](repeating: 1.0, count: 64)
    let readAfterClear = silence.withUnsafeMutableBufferPointer { ptr in
      ring.readNonBlocking(into: ptr.baseAddress!, frameCount: 64)
    }
    XCTAssertEqual(readAfterClear, 0)
    XCTAssertTrue(silence.allSatisfy { $0 == 0 })
  }

  func testSpeechActivityDetectorDetectsBargeInAndUtteranceEnd() {
    var vad = VoiceSpeechActivityDetector(
      speechThreshold: 0.05,
      bargeInFramesRequired: 3,
      silenceDurationSeconds: 0.8
    )

    let f1 = vad.observe(level: 0.12, at: 1.0)
    XCTAssertFalse(f1.speechStarted)
    let f2 = vad.observe(level: 0.15, at: 1.02)
    XCTAssertFalse(f2.speechStarted)
    let f3 = vad.observe(level: 0.18, at: 1.04)
    XCTAssertTrue(f3.speechStarted)
    XCTAssertTrue(f3.isSpeaking)

    let quiet1 = vad.observe(level: 0.01, at: 1.4)
    XCTAssertFalse(quiet1.speechEnded)
    XCTAssertTrue(quiet1.isSpeaking)

    let quiet2 = vad.observe(level: 0.01, at: 1.9)
    XCTAssertTrue(quiet2.speechEnded)
    XCTAssertFalse(quiet2.isSpeaking)
  }

  func testGlobalCallStateLifecycleAndStoppingBarrier() {
    var state = GlobalCallState()
    XCTAssertEqual(state.phase, .idle)

    let id = state.begin()
    XCTAssertNotNil(id)
    XCTAssertNil(state.begin())
    XCTAssertEqual(state.phase, .permission)

    // Stale ID cannot advance state
    XCTAssertFalse(state.permissionGranted(for: "wrong-id"))
    XCTAssertTrue(state.permissionGranted(for: id!))
    XCTAssertEqual(state.phase, .connecting)

    XCTAssertTrue(state.ready(for: id!))
    XCTAssertEqual(state.phase, .listening)
    XCTAssertTrue(state.capturesAudio)
    // Duplicate ready ignored
    XCTAssertFalse(state.ready(for: id!))

    state.update(.responding, for: id!)
    XCTAssertEqual(state.phase, .responding)

    // Stopping barrier blocks restart until didStop()
    XCTAssertEqual(state.stop(), id)
    XCTAssertEqual(state.phase, .stopping)
    XCTAssertNil(state.begin())
    state.didStop()
    XCTAssertEqual(state.phase, .idle)
    XCTAssertNotNil(state.begin())
  }

  func testGlobalCallDeepLinkParsing() {
    let valid = GlobalCallDeepLink(url: URL(string: "termbridge://global/call?host=mac-studio")!)
    XCTAssertEqual(valid?.hostID, "mac-studio")

    let noHost = GlobalCallDeepLink(url: URL(string: "termbridge://global/call")!)
    XCTAssertEqual(noHost?.hostID, "")

    XCTAssertNil(GlobalCallDeepLink(url: URL(string: "termbridge://session?id=1")!))
    XCTAssertNil(GlobalCallDeepLink(url: URL(string: "https://example.com/call")!))
  }

  func testDictationDraftMergesPartialFinalAndSendKeyword() {
    var draft = DictationDraft(initial: "检查一下", sendKeyword: "发送")
    XCTAssertFalse(draft.accept(transcript: "测试", isFinal: false))
    XCTAssertEqual(draft.text, "检查一下测试")

    XCTAssertFalse(draft.accept(transcript: "测试日志", isFinal: true))
    XCTAssertEqual(draft.text, "检查一下测试日志")

    // Final segment with send keyword strips keyword and signals auto-submit
    XCTAssertTrue(draft.accept(transcript: "并修复，发送。", isFinal: true))
    XCTAssertEqual(draft.text, "检查一下测试日志并修复")
  }
}
