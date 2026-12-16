import Foundation

enum SessionSearchMatchField: Equatable, Sendable {
    case none
    case title
    case workspace
    case preview
    case herdrContent

    var badgeText: String? {
        switch self {
        case .herdrContent: return "终端内容"
        case .preview: return "最近输出"
        case .none, .title, .workspace: return nil
        }
    }
}

struct SessionSearchDocument: Sendable {
    let agent: AgentRecord
    let title: String
    let workspaceTitle: String
    let metadata: String
    let preview: String
    let herdrContent: String
}

struct SessionSearchMatch: Identifiable, Equatable, Sendable {
    let agent: AgentRecord
    let title: String
    let workspaceTitle: String
    let score: Double
    let primaryField: SessionSearchMatchField
    let titleHighlights: [Range<String.Index>]
    let snippet: String?
    let snippetHighlights: [Range<String.Index>]

    var id: String { agent.sessionId }
}

/// Bilingual (CJK bigrams + Latin/camelCase/identifier) tokenizer with ANSI stripping.
enum SessionSearchTokenizer {
    struct WeightedToken: Equatable, Sendable {
        let term: String
        let weight: Double
    }

    private static let ansiPattern = try! NSRegularExpression(
        pattern: #"\x1B(?:\[[0-9;?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\))"#
    )

    static func stripANSI(_ raw: String) -> String {
        guard raw.contains("\u{1B}") else { return raw }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return ansiPattern.stringByReplacingMatches(in: raw, range: range, withTemplate: "")
    }

    static func tokenizeDocument(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var tokens: [String] = []
        tokens.reserveCapacity(min(512, text.count / 2 + 4))
        forEachRun(in: text) { run, isCJK in
            if isCJK {
                let chars = Array(run)
                for ch in chars {
                    tokens.append(String(ch))
                }
                if chars.count >= 2 {
                    for idx in 0..<(chars.count - 1) {
                        tokens.append(String([chars[idx], chars[idx + 1]]))
                    }
                }
            } else {
                let lower = run.lowercased()
                tokens.append(lower)
                let subparts = splitCamelAndDigits(run)
                if subparts.count > 1 {
                    for part in subparts where part != lower {
                        tokens.append(part)
                    }
                }
            }
        }
        for compound in extractDottedCompounds(in: text) {
            tokens.append(compound)
        }
        return tokens
    }

    static func tokenizeQuery(_ query: String) -> [WeightedToken] {
        guard !query.isEmpty else { return [] }
        var weightsByTerm: [String: Double] = [:]
        var orderedTerms: [String] = []

        func add(_ term: String, weight: Double) {
            guard !term.isEmpty else { return }
            if let existing = weightsByTerm[term] {
                weightsByTerm[term] = max(existing, weight)
            } else {
                weightsByTerm[term] = weight
                orderedTerms.append(term)
            }
        }

        forEachRun(in: query) { run, isCJK in
            if isCJK {
                let chars = Array(run)
                if chars.count == 1 {
                    add(String(chars[0]), weight: 1.2)
                } else {
                    for idx in 0..<(chars.count - 1) {
                        add(String([chars[idx], chars[idx + 1]]), weight: 1.65)
                    }
                    for ch in chars {
                        add(String(ch), weight: 0.45)
                    }
                }
            } else {
                let lower = run.lowercased()
                add(lower, weight: 1.25)
                let subparts = splitCamelAndDigits(run)
                if subparts.count > 1 {
                    for part in subparts where part != lower {
                        add(part, weight: 0.85)
                    }
                }
            }
        }
        for compound in extractDottedCompounds(in: query) {
            add(compound, weight: 1.55)
        }
        return orderedTerms.compactMap { term in
            weightsByTerm[term].map { WeightedToken(term: term, weight: $0) }
        }
    }

    /// Preserves domain names, filenames, and dotted IP/version identifiers (`x.com`,
    /// `github.com`, `192.168.0.144`, `app.swift`) as high-IDF compound tokens in addition
    /// to their individual alphanumeric parts.
    private static func extractDottedCompounds(in text: String) -> [String] {
        guard text.contains(".") else { return [] }
        var compounds: [String] = []
        var buffer = ""
        var dotCount = 0
        var prevWasDot = false

        func flush() {
            defer {
                buffer.removeAll(keepingCapacity: true)
                dotCount = 0
                prevWasDot = false
            }
            guard dotCount > 0 else { return }
            let trimmed = buffer.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard trimmed.contains("."), trimmed.count >= 3, trimmed.count <= 96 else { return }
            compounds.append(trimmed.lowercased())
        }

        for scalar in text.unicodeScalars {
            if scalar == "." {
                if !buffer.isEmpty && !prevWasDot {
                    buffer.unicodeScalars.append(scalar)
                    dotCount += 1
                    prevWasDot = true
                } else {
                    flush()
                }
            } else if !isCJKScalar(scalar) && CharacterSet.alphanumerics.contains(scalar) {
                buffer.unicodeScalars.append(scalar)
                prevWasDot = false
            } else {
                flush()
            }
        }
        flush()
        return compounds
    }

    private static func forEachRun(in text: String, body: (String, Bool) -> Void) {
        var asciiBuffer = ""
        var cjkBuffer = ""

        func flushASCII() {
            if !asciiBuffer.isEmpty {
                body(asciiBuffer, false)
                asciiBuffer.removeAll(keepingCapacity: true)
            }
        }
        func flushCJK() {
            if !cjkBuffer.isEmpty {
                body(cjkBuffer, true)
                cjkBuffer.removeAll(keepingCapacity: true)
            }
        }

        for scalar in text.unicodeScalars {
            if isCJKScalar(scalar) {
                flushASCII()
                cjkBuffer.unicodeScalars.append(scalar)
            } else if CharacterSet.alphanumerics.contains(scalar) {
                flushCJK()
                asciiBuffer.unicodeScalars.append(scalar)
            } else {
                flushASCII()
                flushCJK()
            }
        }
        flushASCII()
        flushCJK()
    }

    private static func splitCamelAndDigits(_ raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var prevWasLower = false
        var prevWasDigit = false
        var prevWasAlpha = false

        for ch in raw {
            let isUpper = ch.isUppercase
            let isDigit = ch.isNumber
            let isAlpha = ch.isLetter
            let boundary = (!current.isEmpty) && (
                (isUpper && prevWasLower)
                    || (isDigit && prevWasAlpha)
                    || (isAlpha && prevWasDigit)
            )
            if boundary {
                parts.append(current.lowercased())
                current.removeAll(keepingCapacity: true)
            }
            current.append(ch)
            prevWasLower = ch.isLowercase
            prevWasDigit = isDigit
            prevWasAlpha = isAlpha
        }
        if !current.isEmpty { parts.append(current.lowercased()) }
        return parts
    }

    private static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0x3040...0x30FF, // Hiragana & Katakana
             0xAC00...0xD7AF: // Hangul Syllables
            return true
        default:
            return false
        }
    }
}

/// Field-weighted BM25F search index ranking session Titles highest,
/// followed by Workspace/Metadata, Preview, and Herdr terminal content.
final class SessionQuickSearchIndex: @unchecked Sendable {
    private struct IndexedField: Sendable {
        let tf: [String: Int]
        let length: Int
    }

    private struct IndexedDoc: Sendable {
        let document: SessionSearchDocument
        let rawName: String
        let titleLower: String
        let rawNameLower: String
        let workspaceLower: String
        let metadataLower: String
        let previewLower: String
        let herdrLower: String
        let titleField: IndexedField
        let metaField: IndexedField
        let previewField: IndexedField
        let herdrField: IndexedField
    }

    private static let k1: Double = 1.5
    private static let titleWeight: Double = 6.5
    private static let titleB: Double = 0.50
    private static let metaWeight: Double = 3.2
    private static let metaB: Double = 0.50
    private static let previewWeight: Double = 2.0
    private static let previewB: Double = 0.65
    private static let herdrWeight: Double = 1.15
    private static let herdrB: Double = 0.75

    private let docs: [IndexedDoc]
    private let docFreq: [String: Int]
    private let avgTitleLen: Double
    private let avgMetaLen: Double
    private let avgPreviewLen: Double
    private let avgHerdrLen: Double

    init(agents: [AgentRecord], herdrContents: [String: String] = [:]) {
        let groups = SessionDirectory.groups(agents)
        let rowTitleByID: [String: (title: String, workspace: String)] = Dictionary(
            groups.flatMap { group in
                group.rows.map { row in
                    (row.agent.sessionId, (title: row.primaryTitle, workspace: group.id.isEmpty ? "" : group.title))
                }
            },
            uniquingKeysWith: { first, _ in first }
        )

        var indexed: [IndexedDoc] = []
        indexed.reserveCapacity(agents.count)
        var df: [String: Int] = [:]
        var totalTitle = 0
        var totalMeta = 0
        var totalPreview = 0
        var totalHerdr = 0

        for agent in agents {
            let resolved = rowTitleByID[agent.sessionId]
            let displayTitle = resolved?.title ?? SessionDirectory.title(agent)
            let workspaceTitle = resolved?.workspace ?? (agent.workspace ?? "")

            let titleParts = [
                displayTitle,
                agent.name ?? "",
                agent.blockedActionTitle ?? "",
                agent.statusTitle ?? "",
            ].filter { !$0.isEmpty }
            let titleSource = titleParts.joined(separator: " ")

            let metaParts = [
                workspaceTitle,
                agent.agent ?? "",
                agent.paneId ?? "",
                SessionDirectory.shortID(agent),
                agent.compactPath ?? "",
                agent.statusApp ?? "",
            ].filter { !$0.isEmpty }
            let metaSource = metaParts.joined(separator: " ")

            let previewClean = SessionSearchTokenizer.stripANSI(agent.preview ?? "")
                .replacingOccurrences(of: "\r", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let rawHerdr = herdrContents[agent.sessionId] ?? ""
            let herdrClean = SessionSearchTokenizer.stripANSI(rawHerdr)
                .replacingOccurrences(of: "\r", with: "")

            let doc = SessionSearchDocument(
                agent: agent,
                title: displayTitle,
                workspaceTitle: workspaceTitle,
                metadata: metaSource,
                preview: previewClean,
                herdrContent: herdrClean
            )

            let titleField = Self.makeField(titleSource)
            let metaField = Self.makeField(metaSource)
            let previewField = Self.makeField(previewClean)
            let herdrField = Self.makeField(herdrClean)

            totalTitle += titleField.length
            totalMeta += metaField.length
            totalPreview += previewField.length
            totalHerdr += herdrField.length

            var docTerms = Set<String>()
            docTerms.formUnion(titleField.tf.keys)
            docTerms.formUnion(metaField.tf.keys)
            docTerms.formUnion(previewField.tf.keys)
            docTerms.formUnion(herdrField.tf.keys)
            for term in docTerms {
                df[term, default: 0] += 1
            }

            let rawName = (agent.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            indexed.append(IndexedDoc(
                document: doc,
                rawName: rawName,
                titleLower: displayTitle.lowercased(),
                rawNameLower: rawName.lowercased(),
                workspaceLower: workspaceTitle.lowercased(),
                metadataLower: metaSource.lowercased(),
                previewLower: previewClean.lowercased(),
                herdrLower: herdrClean.lowercased(),
                titleField: titleField,
                metaField: metaField,
                previewField: previewField,
                herdrField: herdrField
            ))
        }

        let count = Double(max(1, indexed.count))
        self.docs = indexed
        self.docFreq = df
        self.avgTitleLen = max(1, Double(totalTitle) / count)
        self.avgMetaLen = max(1, Double(totalMeta) / count)
        self.avgPreviewLen = max(1, Double(totalPreview) / count)
        self.avgHerdrLen = max(1, Double(totalHerdr) / count)
    }

    func search(_ rawQuery: String, limit: Int = 40) -> [SessionSearchMatch] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return docs.prefix(limit).map { entry in
                SessionSearchMatch(
                    agent: entry.document.agent,
                    title: entry.document.title,
                    workspaceTitle: entry.document.workspaceTitle,
                    score: 0,
                    primaryField: .none,
                    titleHighlights: [],
                    snippet: nil,
                    snippetHighlights: []
                )
            }
        }

        let queryLower = trimmed.lowercased()
        let clauses = queryLower
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        let queryTokens = SessionSearchTokenizer.tokenizeQuery(trimmed)
        let docCount = Double(max(1, docs.count))

        var results: [SessionSearchMatch] = []
        results.reserveCapacity(min(docs.count, limit))

        for entry in docs {
            // Require every whitespace-separated clause to match somewhere across fields
            // (exact substring, prefix token, or fuzzy subsequence in title).
            guard clauses.allSatisfy({ clause in matchesClause(clause, in: entry) }) else {
                continue
            }

            var bm25Score = 0.0
            var titleSignal = 0.0
            var metaSignal = 0.0
            var previewSignal = 0.0
            var herdrSignal = 0.0

            for qt in queryTokens {
                let df = Double(docFreq[qt.term] ?? 0)
                let idf = log(1.0 + (docCount - df + 0.5) / (df + 0.5))

                let titleTF = normalizedFieldTF(
                    term: qt.term,
                    field: entry.titleField,
                    avgLen: avgTitleLen,
                    weight: Self.titleWeight,
                    b: Self.titleB,
                    allowPrefix: true
                )
                let metaTF = normalizedFieldTF(
                    term: qt.term,
                    field: entry.metaField,
                    avgLen: avgMetaLen,
                    weight: Self.metaWeight,
                    b: Self.metaB,
                    allowPrefix: true
                )
                let previewTF = normalizedFieldTF(
                    term: qt.term,
                    field: entry.previewField,
                    avgLen: avgPreviewLen,
                    weight: Self.previewWeight,
                    b: Self.previewB,
                    allowPrefix: false
                )
                let herdrTF = normalizedFieldTF(
                    term: qt.term,
                    field: entry.herdrField,
                    avgLen: avgHerdrLen,
                    weight: Self.herdrWeight,
                    b: Self.herdrB,
                    allowPrefix: false
                )

                let combinedTF = titleTF + metaTF + previewTF + herdrTF
                if combinedTF > 0 {
                    let termBM25 = idf * ((combinedTF * (Self.k1 + 1.0)) / (combinedTF + Self.k1))
                    bm25Score += qt.weight * termBM25
                    titleSignal += qt.weight * titleTF * idf
                    metaSignal += qt.weight * metaTF * idf
                    previewSignal += qt.weight * previewTF * idf
                    herdrSignal += qt.weight * herdrTF * idf
                }
            }

            // Explicit priority bonuses: Title > Workspace/Meta > Preview > Herdr Content.
            var bonus = 0.0
            if entry.titleLower == queryLower || (!entry.rawNameLower.isEmpty && entry.rawNameLower == queryLower) {
                bonus += 48.0
                titleSignal += 48.0
            } else if entry.titleLower.hasPrefix(queryLower) || (!entry.rawNameLower.isEmpty && entry.rawNameLower.hasPrefix(queryLower)) {
                bonus += 26.0
                titleSignal += 26.0
            } else if entry.titleLower.contains(queryLower) || (!entry.rawNameLower.isEmpty && entry.rawNameLower.contains(queryLower)) {
                bonus += 16.0
                titleSignal += 16.0
            } else if clauses.count > 1 && (clauses.allSatisfy({ entry.titleLower.contains($0) }) || (!entry.rawNameLower.isEmpty && clauses.allSatisfy({ entry.rawNameLower.contains($0) }))) {
                bonus += 12.0
                titleSignal += 12.0
            } else if let fuzzyScore = bestTitleFuzzyScore(query: queryLower, in: entry) {
                bonus += fuzzyScore
                titleSignal += fuzzyScore
            }

            if !entry.workspaceLower.isEmpty {
                if entry.workspaceLower == queryLower {
                    bonus += 10.0
                    metaSignal += 10.0
                } else if entry.workspaceLower.contains(queryLower) {
                    bonus += 7.0
                    metaSignal += 7.0
                } else if let wsFuzzy = fuzzySubsequenceScore(query: queryLower, in: entry.document.workspaceTitle) {
                    let scaled = wsFuzzy * 0.65
                    bonus += scaled
                    metaSignal += scaled
                }
            } else if entry.metadataLower.contains(queryLower) {
                bonus += 5.5
                metaSignal += 5.5
            }

            if entry.previewLower.contains(queryLower) {
                bonus += 4.0
                previewSignal += 4.0
            }
            if entry.herdrLower.contains(queryLower) {
                bonus += 5.5
                herdrSignal += 5.5
            }

            let totalScore = bm25Score + bonus + statusTieBreaker(entry.document.agent)
            guard totalScore > 0.01 else { continue }

            let titleContainsAllClauses = clauses.allSatisfy {
                entry.titleLower.contains($0) || (!entry.rawNameLower.isEmpty && entry.rawNameLower.contains($0))
            }
            let herdrContainsAllClauses = !entry.herdrLower.isEmpty && clauses.allSatisfy {
                entry.herdrLower.contains($0)
            }
            let primaryField: SessionSearchMatchField
            if herdrContainsAllClauses && !titleContainsAllClauses && herdrSignal > 0 {
                primaryField = .herdrContent
            } else if titleSignal > 0 && titleSignal >= max(metaSignal, previewSignal, herdrSignal) * 0.45 {
                primaryField = .title
            } else if metaSignal > 0 && metaSignal >= max(previewSignal, herdrSignal) {
                primaryField = .workspace
            } else if herdrSignal >= previewSignal && herdrSignal > 0 {
                primaryField = .herdrContent
            } else if previewSignal > 0 {
                primaryField = .preview
            } else {
                primaryField = .title
            }

            let titleHighlights = Self.highlightRanges(in: entry.document.title, clauses: clauses)
            let snippetInfo: (text: String, ranges: [Range<String.Index>])? = {
                switch primaryField {
                case .herdrContent:
                    return Self.extractSnippet(from: entry.document.herdrContent, clauses: clauses, queryTokens: queryTokens)
                        ?? Self.extractSnippet(from: entry.document.preview, clauses: clauses, queryTokens: queryTokens)
                case .preview:
                    return Self.extractSnippet(from: entry.document.preview, clauses: clauses, queryTokens: queryTokens)
                case .workspace:
                    if !entry.document.herdrContent.isEmpty,
                       clauses.contains(where: { entry.herdrLower.contains($0) && !entry.workspaceLower.contains($0) }) {
                        return Self.extractSnippet(from: entry.document.herdrContent, clauses: clauses, queryTokens: queryTokens)
                    }
                    return nil
                case .title:
                    if !titleContainsAllClauses, !entry.document.herdrContent.isEmpty,
                       clauses.contains(where: { entry.herdrLower.contains($0) }) {
                        return Self.extractSnippet(from: entry.document.herdrContent, clauses: clauses, queryTokens: queryTokens)
                    }
                    return nil
                case .none:
                    return nil
                }
            }()

            results.append(SessionSearchMatch(
                agent: entry.document.agent,
                title: entry.document.title,
                workspaceTitle: entry.document.workspaceTitle,
                score: totalScore,
                primaryField: primaryField,
                titleHighlights: titleHighlights,
                snippet: snippetInfo?.text,
                snippetHighlights: snippetInfo?.ranges ?? []
            ))
        }

        results.sort { left, right in
            if abs(left.score - right.score) > 0.0001 { return left.score > right.score }
            if left.agent.statusChangedAt != right.agent.statusChangedAt {
                return left.agent.statusChangedAt > right.agent.statusChangedAt
            }
            return left.title.localizedCaseInsensitiveCompare(right.title) == .orderedAscending
        }
        return Array(results.prefix(limit))
    }

    private static func makeField(_ text: String) -> IndexedField {
        let tokens = SessionSearchTokenizer.tokenizeDocument(text)
        var tf: [String: Int] = [:]
        tf.reserveCapacity(min(256, tokens.count))
        for token in tokens {
            tf[token, default: 0] += 1
        }
        return IndexedField(tf: tf, length: tokens.count)
    }

    private func normalizedFieldTF(
        term: String,
        field: IndexedField,
        avgLen: Double,
        weight: Double,
        b: Double,
        allowPrefix: Bool
    ) -> Double {
        guard field.length > 0 else { return 0 }
        var rawTF = Double(field.tf[term] ?? 0)
        if rawTF == 0 && allowPrefix && term.count >= 2 && term.allSatisfy(\.isASCII) {
            for (candidate, count) in field.tf where candidate.hasPrefix(term) {
                rawTF = max(rawTF, Double(count) * 0.65)
            }
        }
        guard rawTF > 0 else { return 0 }
        let norm = (1.0 - b) + b * (Double(field.length) / avgLen)
        return weight * (rawTF / max(0.25, norm))
    }

    private func matchesClause(_ clause: String, in entry: IndexedDoc) -> Bool {
        if entry.titleLower.contains(clause)
            || (!entry.rawNameLower.isEmpty && entry.rawNameLower.contains(clause))
            || entry.workspaceLower.contains(clause)
            || entry.metadataLower.contains(clause)
            || entry.previewLower.contains(clause)
            || entry.herdrLower.contains(clause)
        {
            return true
        }
        if bestTitleFuzzyScore(query: clause, in: entry) != nil
            || fuzzySubsequenceScore(query: clause, in: entry.document.workspaceTitle) != nil
        {
            return true
        }
        // Fallback for multi-char CJK or compound clauses whose tokens match in BM25 fields.
        let clauseTokens = SessionSearchTokenizer.tokenizeQuery(clause)
        guard !clauseTokens.isEmpty else { return false }
        let matched = clauseTokens.filter { qt in
            entry.titleField.tf[qt.term] != nil
                || entry.metaField.tf[qt.term] != nil
                || entry.previewField.tf[qt.term] != nil
                || entry.herdrField.tf[qt.term] != nil
        }
        if clauseTokens.count == 1 { return !matched.isEmpty }
        return Double(matched.count) / Double(clauseTokens.count) >= 0.6
    }

    private func bestTitleFuzzyScore(query: String, in entry: IndexedDoc) -> Double? {
        let primary = fuzzySubsequenceScore(query: query, in: entry.document.title)
        let raw = entry.rawName.isEmpty || entry.rawName == entry.document.title
            ? nil
            : fuzzySubsequenceScore(query: query, in: entry.rawName)
        switch (primary, raw) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    private func fuzzySubsequenceScore(query: String, in target: String) -> Double? {
        guard query.count >= 2 && query.count <= 24 && !target.isEmpty else { return nil }
        let qChars = Array(query.lowercased())
        let origChars = Array(target)
        let lowerChars = Array(target.lowercased())
        guard origChars.count == lowerChars.count else { return nil }

        // Prefer matching at word/camelCase boundaries when choosing a subsequence.
        func isBoundary(_ index: Int) -> Bool {
            if index == 0 { return true }
            let curr = origChars[index]
            let prev = origChars[index - 1]
            if prev.isWhitespace || prev == "-" || prev == "_" || prev == "/" || prev == "." || prev == ":" {
                return true
            }
            if curr.isUppercase && prev.isLowercase {
                return true
            }
            return false
        }

        var qi = 0
        var firstIdx = -1
        var lastIdx = -1
        var consecutive = 0
        var boundaryHits = 0
        var prevIdx = -2

        var ti = 0
        while ti < lowerChars.count && qi < qChars.count {
            if lowerChars[ti] == qChars[qi] {
                // If a boundary match exists shortly ahead and current isn't consecutive/boundary,
                // prefer the boundary char (e.g. "tb" -> 'T' + 'B' in "TermBridge" instead of random 'b').
                var chosen = ti
                if !isBoundary(ti) && ti != prevIdx + 1 {
                    var look = ti + 1
                    while look < lowerChars.count {
                        if lowerChars[look] == qChars[qi] && isBoundary(look) {
                            chosen = look
                            break
                        }
                        look += 1
                    }
                }
                if firstIdx < 0 { firstIdx = chosen }
                if chosen == prevIdx + 1 { consecutive += 1 }
                if isBoundary(chosen) { boundaryHits += 1 }
                prevIdx = chosen
                lastIdx = chosen
                qi += 1
                ti = chosen + 1
            } else {
                ti += 1
            }
        }
        guard qi == qChars.count else { return nil }
        let span = max(1, lastIdx - firstIdx + 1)
        let compactness = Double(qChars.count) / Double(span)
        let boundaryMatch = boundaryHits == qChars.count || (boundaryHits >= 2 && Double(boundaryHits) / Double(qChars.count) >= 0.65)
        // Reject ultra-sparse accidental subsequences across long strings.
        guard boundaryMatch || compactness >= 0.35 || consecutive >= max(1, qChars.count / 2) else { return nil }
        let startBonus = firstIdx == 0 ? 1.5 : 0.0
        let boundaryBonus = Double(boundaryHits) * 1.1
        return 4.5 + compactness * 3.5 + startBonus + boundaryBonus
    }

    private func statusTieBreaker(_ agent: AgentRecord) -> Double {
        if agent.needsAttention { return 0.35 }
        if agent.isWorking { return 0.20 }
        return 0.0
    }

    static func highlightRanges(in text: String, clauses: [String]) -> [Range<String.Index>] {
        guard !text.isEmpty, !clauses.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        for clause in clauses where !clause.isEmpty {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(of: clause, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<text.endIndex)
            {
                ranges.append(found)
                searchStart = found.upperBound
                if ranges.count >= 12 { break }
            }
        }
        return mergeRanges(ranges)
    }

    private static func extractSnippet(
        from content: String,
        clauses: [String],
        queryTokens: [SessionSearchTokenizer.WeightedToken]
    ) -> (text: String, ranges: [Range<String.Index>])? {
        guard !content.isEmpty else { return nil }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
        var bestLine: String?
        var bestScore = 0.0

        for rawLine in lines {
            let cleaned = cleanSnippetLine(String(rawLine))
            guard cleaned.count >= 2 else { continue }
            let lower = cleaned.lowercased()
            var lineScore = 0.0
            for clause in clauses where lower.contains(clause) {
                lineScore += 4.0 + Double(clause.count) * 0.4
            }
            if lineScore == 0 {
                for qt in queryTokens where lower.contains(qt.term) {
                    lineScore += qt.weight
                }
            }
            if lineScore > bestScore {
                bestScore = lineScore
                bestLine = cleaned
            }
        }

        guard let line = bestLine else { return nil }
        let cropped = cropAroundMatch(line, clauses: clauses, maxChars: 84)
        let highlights = highlightRanges(in: cropped, clauses: clauses)
        return (cropped, highlights)
    }

    private static func cleanSnippetLine(_ raw: String) -> String {
        // Strip box-drawing chrome lines and collapse whitespace for clean single-line display.
        let stripped = raw.replacingOccurrences(of: #"[─━│┃┌┐└┘├┤┬┴┼╭╮╰╯]+"#, with: " ", options: .regularExpression)
        let collapsed = stripped.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cropAroundMatch(_ line: String, clauses: [String], maxChars: Int) -> String {
        guard line.count > maxChars else { return line }
        let firstHit = clauses
            .compactMap { line.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive])?.lowerBound }
            .min()
        guard let hit = firstHit else {
            return String(line.prefix(maxChars - 1)) + "…"
        }
        let hitOffset = line.distance(from: line.startIndex, to: hit)
        let half = maxChars / 3
        let startOffset = max(0, hitOffset - half)
        let endOffset = min(line.count, startOffset + maxChars)
        let adjustedStart = max(0, endOffset - maxChars)
        let startIndex = line.index(line.startIndex, offsetBy: adjustedStart)
        let endIndex = line.index(line.startIndex, offsetBy: endOffset)
        let prefix = adjustedStart > 0 ? "…" : ""
        let suffix = endOffset < line.count ? "…" : ""
        return prefix + String(line[startIndex..<endIndex]).trimmingCharacters(in: .whitespaces) + suffix
    }

    private static func mergeRanges(_ ranges: [Range<String.Index>]) -> [Range<String.Index>] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = [sorted[0]]
        for next in sorted.dropFirst() {
            let last = merged[merged.count - 1]
            if next.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, next.upperBound)
            } else {
                merged.append(next)
            }
        }
        return merged
    }
}
