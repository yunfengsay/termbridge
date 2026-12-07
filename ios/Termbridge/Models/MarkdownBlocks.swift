import Foundation

/// Lightweight Markdown block representation for Global chat bubbles and file previews.
enum MarkdownBlock: Equatable, Identifiable, Sendable {
  case heading(level: Int, text: String, index: Int)
  case codeBlock(language: String?, code: String, index: Int)
  case quote(text: String, index: Int)
  case listItem(marker: String, text: String, index: Int)
  case paragraph(text: String, index: Int)

  var id: Int {
    switch self {
    case .heading(_, _, let index),
      .codeBlock(_, _, let index),
      .quote(_, let index),
      .listItem(_, _, let index),
      .paragraph(_, let index):
      return index
    }
  }
}

enum MarkdownBlockParser {
  static func parse(_ source: String) -> [MarkdownBlock] {
    let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var blocks: [MarkdownBlock] = []
    var paragraphLines: [String] = []
    var quoteLines: [String] = []
    var codeLines: [String] = []
    var codeLanguage: String?
    var inCodeBlock = false
    var nextIndex = 0

    func flushParagraph() {
      let text = paragraphLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      paragraphLines.removeAll(keepingCapacity: true)
      guard !text.isEmpty else { return }
      blocks.append(.paragraph(text: text, index: nextIndex))
      nextIndex += 1
    }

    func flushQuote() {
      let text = quoteLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      quoteLines.removeAll(keepingCapacity: true)
      guard !text.isEmpty else { return }
      blocks.append(.quote(text: text, index: nextIndex))
      nextIndex += 1
    }

    func flushCodeBlock() {
      let code = codeLines.joined(separator: "\n")
      let language = codeLanguage
      codeLines.removeAll(keepingCapacity: true)
      codeLanguage = nil
      inCodeBlock = false
      blocks.append(.codeBlock(language: language, code: code, index: nextIndex))
      nextIndex += 1
    }

    for line in lines {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if inCodeBlock {
        if trimmed.hasPrefix("```") {
          flushCodeBlock()
        } else {
          codeLines.append(line)
        }
        continue
      }

      if trimmed.hasPrefix("```") {
        flushParagraph()
        flushQuote()
        inCodeBlock = true
        let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        codeLanguage = lang.isEmpty ? nil : lang
        continue
      }

      if trimmed.isEmpty {
        flushParagraph()
        flushQuote()
        continue
      }

      if let heading = parseHeading(trimmed) {
        flushParagraph()
        flushQuote()
        blocks.append(.heading(level: heading.level, text: heading.text, index: nextIndex))
        nextIndex += 1
        continue
      }

      if trimmed.hasPrefix(">") {
        flushParagraph()
        let content = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        quoteLines.append(content)
        continue
      }

      if let list = parseListItem(trimmed) {
        flushParagraph()
        flushQuote()
        blocks.append(.listItem(marker: list.marker, text: list.text, index: nextIndex))
        nextIndex += 1
        continue
      }

      flushQuote()
      paragraphLines.append(line)
    }

    if inCodeBlock {
      flushCodeBlock()
    } else {
      flushParagraph()
      flushQuote()
    }
    return blocks
  }

  private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
    var level = 0
    for ch in line {
      if ch == "#" { level += 1 } else { break }
    }
    guard (1...6).contains(level) else { return nil }
    let rest = line.dropFirst(level)
    guard rest.first == " " else { return nil }
    let text = rest.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return nil }
    return (level, text)
  }

  private static func parseListItem(_ line: String) -> (marker: String, text: String)? {
    if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
      return ("•", String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces))
    }
    var digits = ""
    var idx = line.startIndex
    while idx < line.endIndex && line[idx].isNumber {
      digits.append(line[idx])
      idx = line.index(after: idx)
    }
    if !digits.isEmpty, idx < line.endIndex, line[idx] == "." {
      let afterDot = line.index(after: idx)
      if afterDot < line.endIndex, line[afterDot] == " " {
        let rest = String(line[line.index(after: afterDot)...]).trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty {
          return ("\(digits).", rest)
        }
      }
    }
    return nil
  }
}
