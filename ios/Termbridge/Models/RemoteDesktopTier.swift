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

struct RemoteDesktopTelemetry: Equatable, Sendable {
  let codecLabel: String?
  let fpsText: String?
  let throughputText: String?
  let rawStatus: String

  /// Parses `desktop_state` fields (`codec`, `video`, `status` e.g. `"已连接 · HEVC · 60 FPS · 320 KB/s"`).
  static func parse(status: String, codec: String?, isVideo: Bool) -> RemoteDesktopTelemetry {
    let normalizedCodec: String? = {
      if let codec, !codec.isEmpty { return codec.uppercased() }
      if status.localizedCaseInsensitiveContains("HEVC") { return "HEVC" }
      if status.localizedCaseInsensitiveContains("H264") || status.localizedCaseInsensitiveContains("H.264") {
        return "H.264"
      }
      return isVideo ? "VIDEO" : nil
    }()

    let parts = status.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
    let fpsPart = parts.first(where: { $0.localizedCaseInsensitiveContains("FPS") })
    let throughputPart = parts.first(where: {
      $0.localizedCaseInsensitiveContains("KB/s")
        || $0.localizedCaseInsensitiveContains("Mbps")
        || $0.contains("静止")
    })
    return RemoteDesktopTelemetry(
      codecLabel: normalizedCodec,
      fpsText: fpsPart,
      throughputText: throughputPart,
      rawStatus: status
    )
  }

  var compactReadout: String {
    let items = [codecLabel, fpsText, throughputText].compactMap { $0 }
    return items.isEmpty ? rawStatus : items.joined(separator: " · ")
  }
}
