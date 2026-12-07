import AVFoundation
import Combine
import UIKit

/// Foreground composer speech-to-text dictation over Host `brain_transcribe_*`.
@MainActor
final class ComposerDictationController: ObservableObject {
  @Published private(set) var isRecording = false
  @Published private(set) var isFinishing = false
  @Published private(set) var inputLevel: Float = 0
  @Published private(set) var error: String?

  var send: (([String: MessagePackValue]) -> Bool)?
  var onDraftUpdated: ((String) -> Void)?
  var onAutoSubmit: (() -> Void)?

  private let audio = CallAudioEngine()
  private var requestID: String?
  private var draft = DictationDraft()
  private var audioPending = false
  private var sendAfterFinish = false
  private var finishTimeout: Task<Void, Never>?
  private var recordLimit: Task<Void, Never>?
  private let inFlightBudget = DispatchSemaphore(value: 6)

  var isActive: Bool { requestID != nil }

  func start(initialDraft: String, hints: [String] = []) {
    guard !isActive else { return }
    let id = UUID().uuidString.lowercased()
    requestID = id
    draft = DictationDraft(initial: initialDraft, sendKeyword: "发送")
    audioPending = false
    sendAfterFinish = false
    error = nil
    isRecording = true
    isFinishing = false
    inputLevel = 0

    Task { [weak self] in
      let allowed = await withCheckedContinuation { done in
        AVAudioApplication.requestRecordPermission { done.resume(returning: $0) }
      }
      guard let self, self.requestID == id else { return }
      guard allowed else {
        self.fail("请在系统设置中允许 Termbridge 访问麦克风。")
        return
      }

      var startFields: [String: MessagePackValue] = [
        "t": .string(DictationProtocol.start),
        "requestId": .string(id),
        "locale": .string(Locale.current.identifier),
      ]
      let boundedHints = Array(Set(hints + ["发送"])).prefix(64)
      if !boundedHints.isEmpty {
        startFields[DictationProtocol.hints] = .array(boundedHints.map(MessagePackValue.string))
      }

      guard self.send?(startFields) == true else {
        self.fail("Host 连接未就绪，无法开始听写。")
        return
      }

      do {
        let budget = self.inFlightBudget
        _ = try await self.audio.start(mode: .captureOnlyDictation, speaker: false) { [weak self] event in
          guard budget.wait(timeout: .now()) == .success else { return }
          Task { @MainActor in
            defer { budget.signal() }
            guard let self, self.requestID == id, !self.isFinishing else { return }
            self.inputLevel = event.observation.level
            guard self.send?([
              "t": .string("brain_transcribe_audio"),
              "requestId": .string(id),
              "data": .binary(event.pcm16),
            ]) == true else {
              self.fail("连接已断开，听写已停止。")
              return
            }
            self.audioPending = true
            if event.observation.speechEnded && self.audioPending {
              self.audioPending = false
              _ = self.send?([
                "t": .string("brain_transcribe_commit"),
                "requestId": .string(id),
              ])
            }
          }
        }
        guard self.requestID == id else {
          await self.audio.stop()
          return
        }
        self.recordLimit = Task { [weak self] in
          try? await Task.sleep(for: .seconds(50))
          guard !Task.isCancelled, let self, self.requestID == id else { return }
          self.finish(shouldSubmit: false)
        }
      } catch {
        if self.requestID == id {
          self.fail(error.localizedDescription)
        }
      }
    }
  }

  func finish(shouldSubmit: Bool = false) {
    guard let id = requestID else { return }
    sendAfterFinish = sendAfterFinish || shouldSubmit
    if isFinishing { return }
    isFinishing = true
    isRecording = false
    inputLevel = 0
    recordLimit?.cancel()
    recordLimit = nil

    Task {
      await audio.stop()
      guard requestID == id else { return }
      if audioPending {
        audioPending = false
        _ = send?(["t": .string("brain_transcribe_commit"), "requestId": .string(id)])
      }
      guard send?(["t": .string("brain_transcribe_finish"), "requestId": .string(id)]) == true else {
        fail("连接已断开。")
        return
      }
      finishTimeout = Task { [weak self] in
        try? await Task.sleep(for: .seconds(8))
        guard !Task.isCancelled, let self, self.requestID == id else { return }
        self.cancel(sendRemoteCancel: false)
      }
    }
  }

  func cancel(sendRemoteCancel: Bool = true) {
    let oldID = requestID
    requestID = nil
    isRecording = false
    isFinishing = false
    inputLevel = 0
    audioPending = false
    sendAfterFinish = false
    recordLimit?.cancel()
    recordLimit = nil
    finishTimeout?.cancel()
    finishTimeout = nil
    if sendRemoteCancel, let oldID {
      _ = send?(["t": .string(DictationProtocol.cancel), "requestId": .string(oldID)])
    }
    Task { await audio.stop() }
  }

  @discardableResult
  func receive(_ message: ControlMessage) -> Bool {
    guard message.type == DictationProtocol.result,
      let id = requestID,
      message.string("requestId") == id
    else { return false }

    if let err = message.string("error"), !err.isEmpty {
      fail(err)
      return true
    }

    if let text = message.string("text") {
      let triggeredSend = draft.accept(transcript: text, isFinal: message.bool("final") == true)
      onDraftUpdated?(draft.text)
      if triggeredSend {
        sendAfterFinish = true
        finish(shouldSubmit: true)
      }
    }

    if message.bool(DictationProtocol.finished) == true {
      let shouldSubmit = sendAfterFinish && !draft.text.isEmpty
      cancel(sendRemoteCancel: false)
      if shouldSubmit {
        onAutoSubmit?()
      }
    }
    return true
  }

  func clearError() { error = nil }

  private func fail(_ message: String) {
    error = message
    cancel(sendRemoteCancel: true)
  }
}
