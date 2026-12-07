import Foundation

enum ArtifactKind: String, Equatable, Sendable {
  case markdown
  case html
  case svg
  case pdf
  case image
  case video
  case audio
  case code
  case binary
}

enum ArtifactPreviewLimits {
  static let maxPreviewBytes = 20 * 1024 * 1024
  static let maxTextDisplayBytes = 256 * 1024
  static let chunkBytes = 128 * 1024
}

/// Parses terminal file references with optional `:line[:col][-endLine[:endCol]]` or
/// `#Lline[Ccol][-LendLine[CendCol]]` suffixes and classifies their preview renderer.
struct ArtifactTarget: Equatable, Hashable, Sendable {
  let rawPath: String
  let path: String
  let line: Int?
  let endLine: Int?

  var fileName: String {
    let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return clean.split(separator: "/").last.map(String.init) ?? path
  }

  var fileExtension: String {
    let name = fileName
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
    return String(name[name.index(after: dot)...]).lowercased()
  }

  var kind: ArtifactKind {
    switch fileExtension {
    case "md", "markdown", "mdx": return .markdown
    case "html", "htm": return .html
    case "svg": return .svg
    case "pdf": return .pdf
    case "png", "jpg", "jpeg", "webp", "gif", "bmp", "ico", "heic", "heif", "avif": return .image
    case "mp4", "mov", "m4v", "webm": return .video
    case "mp3", "m4a", "wav", "ogg", "aac", "flac": return .audio
    case "zip", "tar", "gz", "7z", "dmg", "pkg", "apk", "ipa", "bin", "exe", "dylib", "so", "o", "a", "wasm", "ttf", "otf", "woff", "woff2":
      return .binary
    default:
      return .code
    }
  }

  var lineBadge: String? {
    guard let line else { return nil }
    if let endLine, endLine > line { return "L\(line)-\(endLine)" }
    return "L\(line)"
  }

  static func parse(_ raw: String) -> ArtifactTarget? {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 4_096 else { return nil }
    if trimmed.lowercased().hasPrefix("file://"),
      let url = URL(string: trimmed), url.isFileURL
    {
      trimmed = url.path
    }

    // Match `#L12` or `#L12C4-L20C8`
    if let hashRange = trimmed.range(of: #"#L(\d+)(?:C\d+)?(?:-L(\d+)(?:C\d+)?)?$"#, options: .regularExpression) {
      let suffix = String(trimmed[hashRange])
      let base = String(trimmed[..<hashRange.lowerBound])
      let nums = extractLineNumbers(from: suffix)
      if !base.isEmpty {
        return ArtifactTarget(rawPath: raw, path: base, line: nums.first, endLine: nums.dropFirst().first)
      }
    }

    // Match `:42`, `:42:8`, `:42-50`, `:42:8-50:2`
    if let colonRange = trimmed.range(of: #":(\d+)(?::\d+)?(?:-(\d+)(?::\d+)?)?$"#, options: .regularExpression) {
      let suffix = String(trimmed[colonRange])
      let base = String(trimmed[..<colonRange.lowerBound])
      let nums = extractColonLineNumbers(from: suffix)
      if !base.isEmpty {
        return ArtifactTarget(rawPath: raw, path: base, line: nums.first, endLine: nums.dropFirst().first)
      }
    }

    return ArtifactTarget(rawPath: raw, path: trimmed, line: nil, endLine: nil)
  }

  static func decodeTextPreview(data: Data) -> (text: String, truncated: Bool)? {
    let slice = data.prefix(ArtifactPreviewLimits.maxTextDisplayBytes)
    // Reject obvious binary NUL bytes in prefix
    let probe = slice.prefix(8 * 1024)
    if probe.contains(0) { return nil }
    let truncated = data.count > ArtifactPreviewLimits.maxTextDisplayBytes
    if let utf8 = String(data: slice, encoding: .utf8) {
      return (utf8, truncated)
    }
    if let latin = String(data: slice, encoding: .isoLatin1) {
      return (latin, truncated)
    }
    return nil
  }

  private static func extractLineNumbers(from hashSuffix: String) -> [Int] {
    guard let regex = try? NSRegularExpression(pattern: #"L(\d+)"#) else { return [] }
    let range = NSRange(hashSuffix.startIndex..<hashSuffix.endIndex, in: hashSuffix)
    return regex.matches(in: hashSuffix, range: range).compactMap { match in
      guard let r = Range(match.range(at: 1), in: hashSuffix) else { return nil }
      return Int(hashSuffix[r])
    }
  }

  private static func extractColonLineNumbers(from colonSuffix: String) -> [Int] {
    let stripped = colonSuffix.dropFirst()
    let segments = stripped.split(separator: "-", maxSplits: 1)
    var lines: [Int] = []
    for segment in segments {
      if let firstPart = segment.split(separator: ":", maxSplits: 1).first,
        let number = Int(firstPart)
      {
        lines.append(number)
      }
    }
    return lines
  }
}

struct ArtifactPreviewRequest: Identifiable, Hashable, Sendable {
  let id = UUID()
  let sessionID: String
  let target: ArtifactTarget
}
