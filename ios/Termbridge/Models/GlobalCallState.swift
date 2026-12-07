import Foundation

/// A request ID owns permission, remote setup, audio, and all late callbacks.
struct GlobalCallState: Equatable, Sendable {
  enum Phase: Equatable, Sendable {
    case idle
    case permission
    case connecting
    case listening
    case responding
    case tool
    case stopping
  }

  private(set) var requestID: String?
  private(set) var phase: Phase = .idle

  var isActive: Bool { requestID != nil }
  var capturesAudio: Bool { [.listening, .responding, .tool].contains(phase) }

  mutating func begin() -> String? {
    guard phase == .idle else { return nil }
    let id = UUID().uuidString.lowercased()
    requestID = id
    phase = .permission
    return id
  }

  @discardableResult
  mutating func permissionGranted(for id: String) -> Bool {
    guard requestID == id, phase == .permission else { return false }
    phase = .connecting
    return true
  }

  @discardableResult
  mutating func ready(for id: String) -> Bool {
    guard requestID == id, phase == .connecting else { return false }
    phase = .listening
    return true
  }

  mutating func update(_ next: Phase, for id: String) {
    guard requestID == id, capturesAudio, [.listening, .responding, .tool].contains(next) else {
      return
    }
    phase = next
  }

  /// Invalidate before asynchronously releasing the engine. Start stays disabled until release completes.
  mutating func stop() -> String? {
    let old = requestID
    requestID = nil
    if phase != .idle { phase = .stopping }
    return old
  }

  mutating func didStop() {
    if phase == .stopping { phase = .idle }
  }
}

struct GlobalCallDeepLink: Equatable, Sendable {
  let hostID: String

  init?(url: URL) {
    guard url.scheme?.lowercased() == "termbridge",
      url.host?.lowercased() == "global",
      url.path == "/call",
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return nil }
    hostID = parts.queryItems?.first(where: { $0.name == "host" })?.value ?? ""
  }
}

enum VoiceAudioRoute: Equatable, Sendable {
  case earpiece
  case speaker
  case bluetooth(name: String)
  case wired(name: String)

  var label: String {
    switch self {
    case .earpiece: return "听筒"
    case .speaker: return "扬声器"
    case .bluetooth(let name): return name.isEmpty ? "蓝牙耳机" : name
    case .wired(let name): return name.isEmpty ? "有线耳机" : name
    }
  }

  var symbolName: String {
    switch self {
    case .earpiece: return "ear"
    case .speaker: return "speaker.wave.3.fill"
    case .bluetooth: return "airpodspro"
    case .wired: return "headphones"
    }
  }

  var isExternalAccessory: Bool {
    switch self {
    case .bluetooth, .wired: return true
    case .earpiece, .speaker: return false
    }
  }
}

/// Composes streaming ASR partial and final segments onto an existing composer draft.
/// Mirrors Android `DictationDraft` + `VoiceSendCommand`: sentence boundaries never submit on
/// their own unless the user explicitly speaks the send keyword at the end of a final segment.
struct DictationDraft: Equatable, Sendable {
  private var committed: String
  private var partial: String = ""
  let sendKeyword: String

  init(initial: String = "", sendKeyword: String = "发送") {
    self.committed = initial.trimmingCharacters(in: .whitespacesAndNewlines)
    self.sendKeyword = sendKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var text: String {
    Self.join(committed, partial)
  }

  /// Returns `true` if a finalized segment ended with the explicit send keyword.
  @discardableResult
  mutating func accept(transcript: String, isFinal: Bool) -> Bool {
    let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    if !isFinal {
      partial = clean
      return false
    }
    let parsed = Self.stripSendKeyword(clean, keyword: sendKeyword)
    committed = Self.join(committed, parsed.text)
    partial = ""
    return parsed.shouldSend && !committed.isEmpty
  }

  private static func join(_ lhs: String, _ rhs: String) -> String {
    let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
    let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
    if left.isEmpty { return right }
    if right.isEmpty { return left }
    let needsSpace = (left.last?.isASCII == true && left.last?.isLetter == true)
      && (right.first?.isASCII == true && right.first?.isLetter == true)
    return needsSpace ? "\(left) \(right)" : "\(left)\(right)"
  }

  private static func stripSendKeyword(_ text: String, keyword: String) -> (text: String, shouldSend: Bool) {
    guard !keyword.isEmpty else { return (text, false) }
    let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    guard trimmed.hasSuffix(keyword) else { return (text, false) }
    let stripped = String(trimmed.dropLast(keyword.count))
      .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    return (stripped, true)
  }
}
