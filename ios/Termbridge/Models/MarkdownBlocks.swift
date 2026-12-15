import Foundation

enum MarkdownTableAlignment: Equatable, Sendable {
  case leading
  case center
  case trailing
}

/// Lightweight Markdown block representation for Global chat bubbles and file previews.
enum MarkdownBlock: Equatable, Identifiable, Sendable {
  case heading(level: Int, text: String, index: Int)
  case codeBlock(language: String?, code: String, index: Int)
  case quote(text: String, index: Int)
  case listItem(marker: String, text: String, index: Int)
  case table(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]], index: Int)
  case thematicBreak(index: Int)
  case paragraph(text: String, index: Int)

  var id: Int {
    switch self {
    case .heading(_, _, let index),
      .codeBlock(_, _, let index),
      .quote(_, let index),
      .listItem(_, _, let index),
      .table(_, _, _, let index),
      .thematicBreak(let index),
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

    var lineIndex = 0
    while lineIndex < lines.count {
      let line = lines[lineIndex]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if inCodeBlock {
        if trimmed.hasPrefix("```") {
          flushCodeBlock()
        } else {
          codeLines.append(line)
        }
        lineIndex += 1
        continue
      }

      if trimmed.hasPrefix("```") {
        flushParagraph()
        flushQuote()
        inCodeBlock = true
        let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        codeLanguage = lang.isEmpty ? nil : lang
        lineIndex += 1
        continue
      }

      if trimmed.isEmpty {
        flushParagraph()
        flushQuote()
        lineIndex += 1
        continue
      }

      if let parsedTable = parseTable(lines: lines, startingAt: lineIndex) {
        flushParagraph()
        flushQuote()
        blocks.append(.table(
          headers: parsedTable.headers,
          alignments: parsedTable.alignments,
          rows: parsedTable.rows,
          index: nextIndex
        ))
        nextIndex += 1
        lineIndex = parsedTable.nextIndex
        continue
      }

      if isThematicBreak(trimmed) {
        flushParagraph()
        flushQuote()
        blocks.append(.thematicBreak(index: nextIndex))
        nextIndex += 1
        lineIndex += 1
        continue
      }

      if let heading = parseHeading(trimmed) {
        flushParagraph()
        flushQuote()
        blocks.append(.heading(level: heading.level, text: heading.text, index: nextIndex))
        nextIndex += 1
        lineIndex += 1
        continue
      }

      if trimmed.hasPrefix(">") {
        flushParagraph()
        let content = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        quoteLines.append(content)
        lineIndex += 1
        continue
      }

      if let list = parseListItem(trimmed) {
        flushParagraph()
        flushQuote()
        blocks.append(.listItem(marker: list.marker, text: list.text, index: nextIndex))
        nextIndex += 1
        lineIndex += 1
        continue
      }

      flushQuote()
      paragraphLines.append(line)
      lineIndex += 1
    }

    if inCodeBlock {
      flushCodeBlock()
    } else {
      flushParagraph()
      flushQuote()
    }
    return blocks
  }

  static func formatTableMarkdown(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]]) -> String {
    func escapeCell(_ text: String) -> String {
      text.replacingOccurrences(of: "\n", with: "<br>")
        .replacingOccurrences(of: "|", with: "\\|")
    }
    let headerLine = "| " + headers.map(escapeCell).joined(separator: " | ") + " |"
    let sepLine = "| " + headers.indices.map { idx -> String in
      let align = idx < alignments.count ? alignments[idx] : .leading
      switch align {
      case .leading: return "---"
      case .center: return ":---:"
      case .trailing: return "---:"
      }
    }.joined(separator: " | ") + " |"
    let bodyLines = rows.map { row in
      "| " + headers.indices.map { idx in
        escapeCell(idx < row.count ? row[idx] : "")
      }.joined(separator: " | ") + " |"
    }
    return ([headerLine, sepLine] + bodyLines).joined(separator: "\n")
  }

  private static func isThematicBreak(_ trimmed: String) -> Bool {
    let stripped = trimmed.filter { !$0.isWhitespace }
    guard stripped.count >= 3, let marker = stripped.first else { return false }
    guard marker == "-" || marker == "*" || marker == "_" else { return false }
    return stripped.allSatisfy { $0 == marker }
  }

  private static func splitTableCells(_ line: String) -> [String]? {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, trimmed.contains("|") else { return nil }

    var rawCells: [String] = []
    var current = ""
    var escaped = false
    var inCode = false

    for ch in trimmed {
      if escaped {
        if ch == "|" {
          current.append("|")
        } else {
          current.append("\\")
          current.append(ch)
        }
        escaped = false
        continue
      }
      if ch == "\\" && !inCode {
        escaped = true
        continue
      }
      if ch == "`" {
        inCode.toggle()
        current.append(ch)
        continue
      }
      if ch == "|" && !inCode {
        rawCells.append(current)
        current = ""
        continue
      }
      current.append(ch)
    }
    if escaped { current.append("\\") }
    rawCells.append(current)

    let hadLeadingPipe = trimmed.hasPrefix("|")
    let hadTrailingPipe = trimmed.hasSuffix("|") && !trimmed.hasSuffix("\\|")
    if hadLeadingPipe && !rawCells.isEmpty { rawCells.removeFirst() }
    if hadTrailingPipe && !rawCells.isEmpty { rawCells.removeLast() }

    let cleaned = rawCells.map { normalizeCellText($0) }
    guard !cleaned.isEmpty else { return nil }
    if !hadLeadingPipe && !hadTrailingPipe && cleaned.count < 2 { return nil }
    return cleaned
  }

  private static func normalizeCellText(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    guard trimmed.contains("<") else { return trimmed }
    return trimmed.replacingOccurrences(
      of: #"<br\s*/?>"#,
      with: "\n",
      options: [.regularExpression, .caseInsensitive]
    )
  }

  private static func parseTableAlignments(_ line: String, expectedCount: Int) -> [MarkdownTableAlignment]? {
    guard let cells = splitTableCells(line), cells.count == expectedCount else { return nil }
    var alignments: [MarkdownTableAlignment] = []
    alignments.reserveCapacity(expectedCount)
    for cell in cells {
      let compact = cell.trimmingCharacters(in: .whitespaces)
      guard !compact.isEmpty else { return nil }
      let startsColon = compact.hasPrefix(":")
      let endsColon = compact.hasSuffix(":")
      var middle = compact[...]
      if startsColon { middle = middle.dropFirst() }
      if endsColon && !middle.isEmpty { middle = middle.dropLast() }
      guard !middle.isEmpty, middle.allSatisfy({ $0 == "-" }) else { return nil }
      if startsColon && endsColon {
        alignments.append(.center)
      } else if endsColon {
        alignments.append(.trailing)
      } else {
        alignments.append(.leading)
      }
    }
    return alignments
  }

  private static func parseTable(
    lines: [String],
    startingAt startIndex: Int
  ) -> (headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]], nextIndex: Int)? {
    guard startIndex + 1 < lines.count,
      let headerCells = splitTableCells(lines[startIndex]),
      !headerCells.isEmpty,
      let alignments = parseTableAlignments(lines[startIndex + 1], expectedCount: headerCells.count)
    else {
      return nil
    }
    let colCount = headerCells.count
    var rows: [[String]] = []
    var j = startIndex + 2
    while j < lines.count {
      let trimmed = lines[j].trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty
        || trimmed.hasPrefix("```")
        || trimmed.hasPrefix("~~~")
        || trimmed.hasPrefix(">")
        || isThematicBreak(trimmed)
        || parseHeading(trimmed) != nil
        || !trimmed.contains("|")
      {
        break
      }
      guard var rawRow = splitTableCells(lines[j]) else { break }
      if rawRow.count < colCount {
        rawRow.append(contentsOf: repeatElement("", count: colCount - rawRow.count))
      } else if rawRow.count > colCount {
        let overflow = rawRow[(colCount - 1)...].joined(separator: " | ")
        rawRow = Array(rawRow.prefix(colCount - 1)) + [overflow]
      }
      rows.append(rawRow)
      j += 1
    }
    return (headerCells, alignments, rows, j)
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
