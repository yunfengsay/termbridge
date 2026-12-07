import CryptoKit
import Foundation

/// Fetches a remote file sequentially via Host `session_file_read` / `session_file_result` chunks.
@MainActor
final class SessionFileReader: ObservableObject {
  struct LoadedFile {
    let resolvedPath: String
    let name: String
    let size: Int
    let version: String
    let data: Data
    let sha256: String
    let tempFileURL: URL?
  }

  enum LoadState {
    case idle
    case loading(progress: Double)
    case loaded(LoadedFile)
    case failed(String)
  }

  @Published private(set) var state: LoadState = .idle

  private let settings: ConnectionSettings
  private let sessionID: String
  private let target: ArtifactTarget
  private var client: TermbridgeClient?
  private var activeRequestID: String?
  private var expectedVersion: String?
  private var expectedSize: Int?
  private var resolvedPath: String?
  private var resolvedName: String?
  private var buffer = Data()
  private var tempURL: URL?
  private var timeoutWork: DispatchWorkItem?
  private var started = false

  init(settings: ConnectionSettings, sessionID: String, target: ArtifactTarget) {
    self.settings = settings
    self.sessionID = sessionID
    self.target = target
  }

  func start() {
    guard !started else { return }
    started = true
    reload()
  }

  func reload() {
    cleanupTempFile()
    timeoutWork?.cancel()
    timeoutWork = nil
    client?.disconnect()
    client = nil
    activeRequestID = nil
    expectedVersion = nil
    expectedSize = nil
    resolvedPath = nil
    resolvedName = nil
    buffer = Data()
    state = .loading(progress: 0)

    if let error = settings.validationError {
      state = .failed(error)
      return
    }
    let next = TermbridgeClient(settings: settings, listener: self)
    client = next
    next.connect()
  }

  func stop() {
    started = false
    timeoutWork?.cancel()
    timeoutWork = nil
    client?.disconnect()
    client = nil
    cleanupTempFile()
  }

  private func requestNextChunk(offset: Int) {
    guard let client else { return }
    let requestID = UUID().uuidString.lowercased()
    activeRequestID = requestID
    var fields: [String: MessagePackValue] = [
      "t": .string("session_file_read"),
      "requestId": .string(requestID),
      "sessionId": .string(sessionID),
      "path": .string(target.rawPath),
      "offset": .int(Int64(offset)),
    ]
    if let version = expectedVersion, offset > 0 {
      fields["version"] = .string(version)
    }
    guard client.sendControl(fields) else {
      fail("无法向 Host 发送文件读取请求。")
      return
    }
    timeoutWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.fail("读取文件超时，请检查连接后重试。")
    }
    timeoutWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
  }

  private func handleFileResult(_ message: ControlMessage) {
    guard message.string("requestId") == activeRequestID else { return }
    timeoutWork?.cancel()
    timeoutWork = nil
    activeRequestID = nil

    if let error = message.string("error"), !error.isEmpty {
      fail(error)
      return
    }
    guard let chunk = SessionFileChunk(message: message) else {
      fail("Host 返回了无效的文件分片。")
      return
    }
    guard chunk.size <= ArtifactPreviewLimits.maxPreviewBytes else {
      fail("文件大小超过预览上限（20 MB）。")
      return
    }
    if let expectedVersion, expectedVersion != chunk.version {
      fail("文件在读取过程中发生变化，请刷新重试。")
      return
    }
    if let expectedSize, expectedSize != chunk.size {
      fail("文件大小在读取过程中发生变化，请刷新重试。")
      return
    }
    guard chunk.offset == buffer.count else {
      fail("文件分片偏移不一致。")
      return
    }

    expectedVersion = chunk.version
    expectedSize = chunk.size
    resolvedPath = chunk.path ?? target.path
    resolvedName = chunk.name
    buffer.append(chunk.data)

    let progress = chunk.size > 0 ? min(1.0, Double(buffer.count) / Double(chunk.size)) : 1.0
    if chunk.eof {
      finishReading(
        path: resolvedPath ?? target.path,
        name: resolvedName ?? target.fileName,
        size: chunk.size,
        version: chunk.version
      )
    } else {
      state = .loading(progress: progress)
      requestNextChunk(offset: buffer.count)
    }
  }

  private func finishReading(path: String, name: String, size: Int, version: String) {
    client?.disconnect()
    client = nil
    let data = buffer
    let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let tempFile = writeTempFile(name: name, data: data)
    tempURL = tempFile
    state = .loaded(
      LoadedFile(
        resolvedPath: path,
        name: name,
        size: size,
        version: version,
        data: data,
        sha256: sha,
        tempFileURL: tempFile
      ))
  }

  private func writeTempFile(name: String, data: Data) -> URL? {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("termbridge-preview-\(UUID().uuidString)", isDirectory: true)
    let safeName = name.components(separatedBy: CharacterSet(charactersIn: "/\\")).last ?? "file"
    let url = dir.appendingPathComponent(safeName.isEmpty ? "file" : safeName)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
      return url
    } catch {
      return nil
    }
  }

  private func cleanupTempFile() {
    guard let tempURL else { return }
    try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent())
    self.tempURL = nil
  }

  private func fail(_ message: String) {
    timeoutWork?.cancel()
    timeoutWork = nil
    client?.disconnect()
    client = nil
    state = .failed(message)
  }
}

extension SessionFileReader: TermbridgeClientListener {
  nonisolated func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
    Task { @MainActor in
      guard self.client === client else { return }
      switch state {
      case .failed(let message): self.fail(message)
      case .disconnected:
        if case .loading = self.state { self.fail("连接已断开。") }
      default: break
      }
    }
  }

  nonisolated func clientIsReady(_ client: TermbridgeClient) {
    Task { @MainActor in
      guard self.client === client else { return }
      requestNextChunk(offset: 0)
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
    Task { @MainActor in
      guard self.client === client else { return }
      switch message.type {
      case "session_file_result":
        handleFileResult(message)
      case "error":
        fail(message.string("message") ?? "Host 拒绝了文件读取请求。")
      default:
        break
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
}
