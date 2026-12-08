import Foundation

/// Remote desktop bitrate & framerate tiers synchronized with `packages/desktop-ui/src/viewer.js`
/// and `packages/host/src/remoteDesktop/service.ts` (15 / 30 / 60 FPS hardware WebCodecs pipeline).
enum RemoteDesktopQualityTier: Int, CaseIterable, Identifiable, Sendable {
  case dataSaver = 15
  case balanced = 30
  case ultraSmooth = 60

  static let defaultsKey = "desktopFrameRate"

  var id: Int { rawValue }
  var fps: Int { rawValue }

  var shortLabel: String {
    switch self {
    case .dataSaver: return "省流 15"
    case .balanced: return "均衡 30"
    case .ultraSmooth: return "极速 60"
    }
  }

  var menuTitle: String {
    switch self {
    case .dataSaver: return "15 FPS · 省流（≤1.8 Mbps · 1280p）"
    case .balanced: return "30 FPS · 均衡（≤3.6 Mbps）"
    case .ultraSmooth: return "60 FPS · 极速（默认 · 硬解 60fps）"
    }
  }

  static func resolve(_ raw: Int) -> RemoteDesktopQualityTier {
    RemoteDesktopQualityTier(rawValue: raw) ?? .ultraSmooth
  }
}

/// High-level clarity + traffic presets combining framerate, zoom-adaptive capture width,
/// and hardware bitrate caps (`saver` / `balanced` / `smooth` / `sharp`).
enum RemoteDesktopQualityPreset: String, CaseIterable, Identifiable, Sendable {
  case saver
  case balanced
  case smooth
  case sharp

  static let defaultsKey = "desktopQualityPreset"

  var id: String { rawValue }

  var fps: Int {
    switch self {
    case .saver: return 15
    case .balanced, .sharp: return 30
    case .smooth: return 60
    }
  }

  var shortLabel: String {
    switch self {
    case .saver: return "省流 15"
    case .balanced: return "均衡 30"
    case .smooth: return "极速 60"
    case .sharp: return "超清 4K"
    }
  }

  var menuTitle: String {
    switch self {
    case .saver: return "省流 · 15 FPS（1280–1600p · 最低流量）"
    case .balanced: return "均衡 · 30 FPS（放大自动升至 2560p）"
    case .smooth: return "极速 · 60 FPS（硬解流畅 · 放大升至 2560p）"
    case .sharp: return "超清文字 · 30 FPS（最高 4K 原画 · 放大不糊）"
    }
  }

  static func resolve(rawPreset: String?, fallbackFPS: Int = 60) -> RemoteDesktopQualityPreset {
    if let rawPreset, let preset = RemoteDesktopQualityPreset(rawValue: rawPreset) {
      return preset
    }
    if fallbackFPS <= 15 { return .saver }
    if fallbackFPS <= 30 { return .balanced }
    return .smooth
  }
}

/// Automatic reconnect policy for transient Remote Desktop drops (network jitter, display switch,
/// or temporary ScreenCaptureKit stop), while never looping on fatal auth/permission errors.
enum RemoteDesktopReconnectPolicy {
  static let maxAutoAttempts = 5

  static func shouldAutoReconnect(reason: String, attempt: Int) -> Bool {
    guard attempt < maxAutoAttempts else { return false }
    let lowered = reason.lowercased()
    let nonRetryable = [
      "permission",
      "屏幕录制",
      "登录失败",
      "已取消登录",
      "密码",
      "password",
      "authentication",
      "fingerprint",
      "limit reached",
      "replaced",
      "invalid",
    ]
    return !nonRetryable.contains { lowered.contains($0) }
  }

  static func delaySeconds(forAttempt attempt: Int) -> TimeInterval {
    let delays: [TimeInterval] = [1.0, 2.0, 4.0, 8.0, 12.0]
    let clamped = max(0, min(delays.count - 1, attempt))
    return delays[clamped]
  }

  static func friendlyReason(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "桌面连接已断开" }
    if trimmed.localizedCaseInsensitiveContains("Desktop capture stopped") {
      return "Mac 桌面采集已中断（网络波动或屏幕切换）"
    }
    if trimmed.localizedCaseInsensitiveContains("Desktop connection expired") {
      return "桌面连接超时，网络可能出现波动"
    }
    return trimmed
  }
}

struct RemoteDesktopTelemetry: Equatable, Sendable {
  let codecLabel: String?
  let resolutionText: String?
  let fpsText: String?
  let throughputText: String?
  let rawStatus: String

  /// Parses `desktop_state` fields (`codec`, `video`, `width`, `height`, `status`).
  static func parse(
    status: String,
    codec: String?,
    isVideo: Bool,
    width: Int = 0,
    height: Int = 0
  ) -> RemoteDesktopTelemetry {
    let normalizedCodec: String? = {
      if let codec, !codec.isEmpty {
        let upper = codec.uppercased()
        return upper == "H264" ? "H.264" : upper
      }
      if status.localizedCaseInsensitiveContains("HEVC") { return "HEVC" }
      if status.localizedCaseInsensitiveContains("H264") || status.localizedCaseInsensitiveContains("H.264") {
        return "H.264"
      }
      return isVideo ? "VIDEO" : nil
    }()

    let resolution: String? = (width > 0 && height > 0) ? "\(width)×\(height)" : nil

    let parts = status.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
    let fpsPart = parts.first(where: { $0.localizedCaseInsensitiveContains("FPS") })
    let throughputPart = parts.first(where: {
      $0.localizedCaseInsensitiveContains("KB/s")
        || $0.localizedCaseInsensitiveContains("Mbps")
        || $0.contains("静止")
    })
    return RemoteDesktopTelemetry(
      codecLabel: normalizedCodec,
      resolutionText: resolution,
      fpsText: fpsPart,
      throughputText: throughputPart,
      rawStatus: status
    )
  }

  var compactReadout: String {
    let codecBadge = codecLabel.map { "\($0) 硬解" }
    let items = [codecBadge, resolutionText, fpsText, throughputText].compactMap { $0 }
    return items.isEmpty ? rawStatus : items.joined(separator: " · ")
  }
}
