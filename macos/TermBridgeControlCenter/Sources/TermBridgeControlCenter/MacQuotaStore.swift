import Darwin
import Foundation

struct ModelQuotaWindow: Codable, Equatable, Sendable {
    let label: String
    let remainingPercent: Double
    let usedPercent: Double
    let resetsAt: Date?

    var roundedRemaining: Int {
        Int(min(100, max(0, remainingPercent)).rounded())
    }

    var roundedUsed: Int {
        Int(min(100, max(0, usedPercent)).rounded())
    }

    var clampedRemainingFraction: Double {
        min(1.0, max(0.0, remainingPercent / 100.0))
    }

    func isResetPassed(now: Date = Date()) -> Bool {
        guard let resetsAt else { return false }
        return resetsAt <= now
    }

    func resetCountdownText(now: Date = Date()) -> String? {
        guard let resetsAt else { return nil }
        let seconds = Int(resetsAt.timeIntervalSince(now))
        if seconds <= 0 { return "已到重置点" }
        if seconds >= 86_400 {
            let days = seconds / 86_400
            let hours = (seconds % 86_400) / 3_600
            return hours > 0 ? "\(days)天\(hours)h" : "\(days)天"
        }
        if seconds >= 3_600 {
            let hours = seconds / 3_600
            let minutes = (seconds % 3_600) / 60
            return minutes > 0 ? "\(hours)h\(minutes)m" : "\(hours)h"
        }
        return "\(max(1, seconds / 60))m"
    }
}

struct GeminiQuotaSnapshot: Codable, Equatable, Sendable {
    let updatedAt: Date
    let planTier: String?
    let model: String?
    let fiveHour: ModelQuotaWindow?
    let weekly: ModelQuotaWindow?

    var compactModelLabel: String? {
        guard let raw = model?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return planTier?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if raw.lowercased().hasPrefix("gemini ") {
            return String(raw.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        return raw
    }

    var lowestRemainingPercent: Double? {
        switch (fiveHour?.remainingPercent, weekly?.remainingPercent) {
        case let (a?, b?): return min(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }
}

struct CodexQuotaSnapshot: Codable, Equatable, Sendable {
    let updatedAt: Date
    let fiveHour: ModelQuotaWindow?
    let weekly: ModelQuotaWindow?
    let recent7dInputTokens: Int64
    let recent7dCachedInputTokens: Int64
    let recent7dOutputTokens: Int64
    let recent7dTotalTokens: Int64
    let recent7dSessionCount: Int
    let creditsBalance: Double?

    var cacheHitPercent: Double? {
        guard recent7dInputTokens > 0, recent7dCachedInputTokens >= 0 else { return nil }
        return min(100.0, Double(recent7dCachedInputTokens) / Double(recent7dInputTokens) * 100.0)
    }

    var lowestRemainingPercent: Double? {
        switch (fiveHour?.remainingPercent, weekly?.remainingPercent) {
        case let (a?, b?): return min(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }
}

struct ModelQuotaHistoryEntry: Codable, Equatable, Identifiable, Sendable {
    let ts: Int64
    let gemini5h: Double?
    let geminiWeekly: Double?
    let geminiModel: String?
    let codex5h: Double?
    let codexWeekly: Double?
    let codex7dOutputTokens: Int64?
    let codex7dTotalTokens: Int64?

    var id: Int64 { ts }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(ts) / 1000.0) }
}

struct MacQuotaState: Equatable, Sendable {
    var gemini: GeminiQuotaSnapshot?
    var codex: CodexQuotaSnapshot?
    var history: [ModelQuotaHistoryEntry] = []

    var hasAnyData: Bool {
        gemini != nil || codex != nil
    }

    static func formatTokenCount(_ value: Int64) -> String {
        let absVal = Double(max(0, value))
        if absVal >= 1_000_000_000 {
            return String(format: "%.2fB", absVal / 1_000_000_000)
        }
        if absVal >= 1_000_000 {
            return String(format: "%.2fM", absVal / 1_000_000)
        }
        if absVal >= 1_000 {
            return String(format: "%.1fK", absVal / 1_000)
        }
        return "\(max(0, value))"
    }
}

/// Reads live local Gemini (`~/.termbridge/agy-quota.json`) and Codex
/// (`~/.codex/sessions/.../rollout-*.jsonl`) quota & token metrics, and appends
/// deduplicated usage snapshots to `~/.termbridge/quota-history.jsonl` (0600, no secrets).
final class MacQuotaStore: @unchecked Sendable {
    private let lock = NSLock()
    private let agyQuotaURL: URL
    private let codexSessionsRootURL: URL
    private let historyURL: URL
    private let recordHistory: Bool

    private var lastScanAt: Date = .distantPast
    private var lastAgyStamp: String = ""
    private var lastCodexStamp: String = ""
    private var cachedState = MacQuotaState()

    private static let minScanInterval: TimeInterval = 12
    private static let historyPeriodicIntervalMs: Int64 = 30 * 60 * 1_000
    private static let maxHistoryLines = 500
    private static let codexTailReadBytes = 196_608
    private static let maxRecentCodexFiles = 18

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        agyQuotaURL: URL? = nil,
        codexSessionsRootURL: URL? = nil,
        historyURL: URL? = nil,
        recordHistory: Bool = true
    ) {
        self.agyQuotaURL = agyQuotaURL ?? homeDirectory.appendingPathComponent(".termbridge/agy-quota.json")
        self.codexSessionsRootURL = codexSessionsRootURL ?? homeDirectory.appendingPathComponent(".codex/sessions")
        self.historyURL = historyURL ?? homeDirectory.appendingPathComponent(".termbridge/quota-history.jsonl")
        self.recordHistory = recordHistory
    }

    func refresh(now: Date = Date(), force: Bool = false) -> MacQuotaState {
        lock.lock()
        defer { lock.unlock() }

        if !force && cachedState.hasAnyData && now.timeIntervalSince(lastScanAt) < Self.minScanInterval {
            return cachedState
        }
        lastScanAt = now

        let agyStamp = Self.fileStamp(for: agyQuotaURL)
        let recentCodexFiles = Self.findRecentCodexRollouts(root: codexSessionsRootURL, now: now)
        let codexStamp = recentCodexFiles.prefix(6).map { "\($0.url.lastPathComponent):\($0.size):\($0.mtimeMs)" }.joined(separator: "|")

        if !force && agyStamp == lastAgyStamp && codexStamp == lastCodexStamp && (cachedState.hasAnyData || (agyStamp.isEmpty && codexStamp.isEmpty)) {
            return cachedState
        }
        lastAgyStamp = agyStamp
        lastCodexStamp = codexStamp

        let gemini = Self.readGeminiQuota(from: agyQuotaURL)
        let codex = Self.readCodexQuota(from: recentCodexFiles, now: now)
        var historyEntries = Self.readHistoryEntries(from: historyURL)

        if recordHistory && (gemini != nil || codex != nil) {
            let candidate = ModelQuotaHistoryEntry(
                ts: Int64((now.timeIntervalSince1970 * 1000.0).rounded()),
                gemini5h: gemini?.fiveHour?.remainingPercent,
                geminiWeekly: gemini?.weekly?.remainingPercent,
                geminiModel: gemini?.compactModelLabel,
                codex5h: codex?.fiveHour?.remainingPercent,
                codexWeekly: codex?.weekly?.remainingPercent,
                codex7dOutputTokens: codex.map { $0.recent7dOutputTokens > 0 ? $0.recent7dOutputTokens : nil } ?? nil,
                codex7dTotalTokens: codex.map { $0.recent7dTotalTokens > 0 ? $0.recent7dTotalTokens : nil } ?? nil
            )
            if Self.shouldAppend(candidate: candidate, previous: historyEntries.last) {
                historyEntries.append(candidate)
                Self.persistHistory(entries: historyEntries, to: historyURL)
            }
        }

        let recentHistory = Array(historyEntries.suffix(12).reversed())
        cachedState = MacQuotaState(gemini: gemini, codex: codex, history: recentHistory)
        return cachedState
    }

    static func shouldAppend(candidate: ModelQuotaHistoryEntry, previous: ModelQuotaHistoryEntry?) -> Bool {
        guard let previous else { return true }
        if candidate.ts - previous.ts >= historyPeriodicIntervalMs { return true }
        if roundedDiffers(candidate.gemini5h, previous.gemini5h) { return true }
        if roundedDiffers(candidate.geminiWeekly, previous.geminiWeekly) { return true }
        if roundedDiffers(candidate.codex5h, previous.codex5h) { return true }
        if roundedDiffers(candidate.codexWeekly, previous.codexWeekly) { return true }
        if let curOut = candidate.codex7dOutputTokens, let prevOut = previous.codex7dOutputTokens,
           abs(curOut - prevOut) >= 250_000 {
            return true
        }
        return false
    }

    private static func roundedDiffers(_ lhs: Double?, _ rhs: Double?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return false
        case (_?, nil), (nil, _?): return true
        case let (a?, b?):
            return Int(a.rounded()) != Int(b.rounded()) || abs(a - b) >= 1.0
        }
    }

    // MARK: - Gemini (`agy-quota.json`)

    static func readGeminiQuota(from url: URL) -> GeminiQuotaSnapshot? {
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let quota = root["quota"] as? [String: Any] else {
            return nil
        }
        let updatedAt = (root["updated_at"] as? String).flatMap(parseISO8601)
            ?? ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date())
        let planTier = nonEmpty(root["plan_tier"] as? String)
        let model = nonEmpty(root["model"] as? String)
        let fiveHour = parseGeminiBucket(quota["gemini-5h"] as? [String: Any], label: "5h", fallbackNow: updatedAt)
        let weekly = parseGeminiBucket(quota["gemini-weekly"] as? [String: Any], label: "周", fallbackNow: updatedAt)
        guard fiveHour != nil || weekly != nil else { return nil }
        return GeminiQuotaSnapshot(
            updatedAt: updatedAt,
            planTier: planTier,
            model: model,
            fiveHour: fiveHour,
            weekly: weekly
        )
    }

    private static func parseGeminiBucket(_ dict: [String: Any]?, label: String, fallbackNow: Date) -> ModelQuotaWindow? {
        guard let dict, let fraction = numberAsDouble(dict["remaining_fraction"]) else { return nil }
        let clampedFraction = min(1.0, max(0.0, fraction))
        let remaining = clampedFraction * 100.0
        let resetsAt: Date?
        if let resetStr = dict["reset_time"] as? String, let parsed = parseISO8601(resetStr) {
            resetsAt = parsed
        } else if let resetSec = numberAsDouble(dict["reset_in_seconds"]), resetSec > 0 {
            resetsAt = fallbackNow.addingTimeInterval(resetSec)
        } else {
            resetsAt = nil
        }
        return ModelQuotaWindow(
            label: label,
            remainingPercent: remaining,
            usedPercent: max(0.0, 100.0 - remaining),
            resetsAt: resetsAt
        )
    }

    // MARK: - Codex (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`)

    private struct RolloutCandidate {
        let url: URL
        let mtimeMs: Int64
        let size: UInt64
    }

    private struct ParsedRolloutUsage {
        let eventDate: Date
        let fiveHour: ModelQuotaWindow?
        let weekly: ModelQuotaWindow?
        let creditsBalance: Double?
        let inputTokens: Int64
        let cachedInputTokens: Int64
        let outputTokens: Int64
        let totalTokens: Int64
        let hasRateLimits: Bool
    }

    private static func findRecentCodexRollouts(root: URL, now: Date) -> [RolloutCandidate] {
        let fm = FileManager.default
        guard let years = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        let sevenDaysAgoMs = Int64((now.addingTimeInterval(-7 * 86_400).timeIntervalSince1970 * 1000.0).rounded())
        var candidates: [RolloutCandidate] = []
        let sortedYears = years.sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(2)
        for yearURL in sortedYears {
            let months = (try? fm.contentsOfDirectory(at: yearURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?
                .sorted { $0.lastPathComponent > $1.lastPathComponent } ?? []
            for monthURL in months.prefix(3) {
                let days = (try? fm.contentsOfDirectory(at: monthURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?
                    .sorted { $0.lastPathComponent > $1.lastPathComponent } ?? []
                for dayURL in days.prefix(12) {
                    guard let files = try? fm.contentsOfDirectory(
                        at: dayURL,
                        includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
                        options: [.skipsHiddenFiles]
                    ) else { continue }
                    for fileURL in files where fileURL.pathExtension == "jsonl" {
                        guard let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                              values.isRegularFile == true,
                              let mtime = values.contentModificationDate else { continue }
                        let mtimeMs = Int64((mtime.timeIntervalSince1970 * 1000.0).rounded())
                        let size = UInt64(max(0, values.fileSize ?? 0))
                        if mtimeMs >= sevenDaysAgoMs || candidates.count < 4 {
                            candidates.append(RolloutCandidate(url: fileURL, mtimeMs: mtimeMs, size: size))
                        }
                    }
                }
            }
        }
        candidates.sort { $0.mtimeMs > $1.mtimeMs }
        return Array(candidates.prefix(maxRecentCodexFiles))
    }

    private static func readCodexQuota(from files: [RolloutCandidate], now: Date) -> CodexQuotaSnapshot? {
        guard !files.isEmpty else { return nil }
        let sevenDaysAgo = now.addingTimeInterval(-7 * 86_400)
        var latestRateLimitRecord: ParsedRolloutUsage?
        var sumInput: Int64 = 0
        var sumCached: Int64 = 0
        var sumOutput: Int64 = 0
        var sumTotal: Int64 = 0
        var countedSessions = 0

        for candidate in files {
            guard let parsed = parseTailTokenCount(from: candidate.url, fallbackMtimeMs: candidate.mtimeMs) else {
                continue
            }
            let fileDate = Date(timeIntervalSince1970: TimeInterval(candidate.mtimeMs) / 1000.0)
            if fileDate >= sevenDaysAgo && parsed.totalTokens > 0 {
                sumInput += parsed.inputTokens
                sumCached += parsed.cachedInputTokens
                sumOutput += parsed.outputTokens
                sumTotal += parsed.totalTokens
                countedSessions += 1
            }
            if parsed.hasRateLimits {
                if let currentBest = latestRateLimitRecord {
                    if parsed.eventDate > currentBest.eventDate {
                        latestRateLimitRecord = parsed
                    }
                } else {
                    latestRateLimitRecord = parsed
                }
            }
        }

        guard latestRateLimitRecord != nil || countedSessions > 0 else { return nil }
        let best = latestRateLimitRecord
        return CodexQuotaSnapshot(
            updatedAt: best?.eventDate ?? Date(timeIntervalSince1970: TimeInterval(files[0].mtimeMs) / 1000.0),
            fiveHour: best?.fiveHour,
            weekly: best?.weekly,
            recent7dInputTokens: sumInput,
            recent7dCachedInputTokens: sumCached,
            recent7dOutputTokens: sumOutput,
            recent7dTotalTokens: sumTotal,
            recent7dSessionCount: countedSessions,
            creditsBalance: best?.creditsBalance
        )
    }

    private static func parseTailTokenCount(from url: URL, fallbackMtimeMs: Int64) -> ParsedRolloutUsage? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let endOffset = try? handle.seekToEnd(), endOffset > 0 else { return nil }
        let readLen = min(endOffset, UInt64(codexTailReadBytes))
        let startOffset = endOffset - readLen
        try? handle.seek(toOffset: startOffset)
        guard let chunk = try? handle.readToEnd(), !chunk.isEmpty else { return nil }

        let lines = chunk.split(separator: UInt8(ascii: "\n"))
        // Skip first partial line when reading from a mid-file offset.
        let completeLines = startOffset > 0 ? lines.dropFirst() : lines[...]
        for lineSlice in completeLines.reversed() {
            // Fast prefilter so we avoid JSON decoding unrelated reasoning/tool lines.
            guard memmemSlice(lineSlice, needle: "\"token_count\"") else { continue }
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(lineSlice))) as? [String: Any],
                  (obj["type"] as? String) == "event_msg",
                  let payload = obj["payload"] as? [String: Any],
                  (payload["type"] as? String) == "token_count" else {
                continue
            }
            let eventDate = (obj["timestamp"] as? String).flatMap(parseISO8601)
                ?? Date(timeIntervalSince1970: TimeInterval(fallbackMtimeMs) / 1000.0)
            let info = payload["info"] as? [String: Any]
            let usage = info?["total_token_usage"] as? [String: Any]
            let inputTokens = numberAsInt64(usage?["input_tokens"]) ?? 0
            let cachedTokens = numberAsInt64(usage?["cached_input_tokens"]) ?? 0
            let outputTokens = numberAsInt64(usage?["output_tokens"]) ?? 0
            let totalTokens = numberAsInt64(usage?["total_tokens"]) ?? (inputTokens + outputTokens)

            var fiveHour: ModelQuotaWindow?
            var weekly: ModelQuotaWindow?
            var creditsBalance: Double?
            var hasRateLimits = false

            if let rateLimits = payload["rate_limits"] as? [String: Any] {
                for key in ["primary", "secondary"] {
                    guard let bucket = rateLimits[key] as? [String: Any],
                          let used = numberAsDouble(bucket["used_percent"]) else { continue }
                    let clampedUsed = min(100.0, max(0.0, used))
                    let remaining = max(0.0, 100.0 - clampedUsed)
                    let resetsAt = numberAsDouble(bucket["resets_at"]).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
                    let mins = numberAsInt64(bucket["window_minutes"]) ?? 0
                    if mins > 0 && mins <= 360 {
                        fiveHour = ModelQuotaWindow(label: "5h", remainingPercent: remaining, usedPercent: clampedUsed, resetsAt: resetsAt)
                        hasRateLimits = true
                    } else {
                        weekly = ModelQuotaWindow(label: "周", remainingPercent: remaining, usedPercent: clampedUsed, resetsAt: resetsAt)
                        hasRateLimits = true
                    }
                }
                if let credits = rateLimits["credits"] as? [String: Any],
                   (credits["has_credits"] as? Bool) == true,
                   let balStr = credits["balance"] as? String,
                   let bal = Double(balStr), bal > 0 {
                    creditsBalance = bal
                }
            }
            if hasRateLimits || totalTokens > 0 {
                return ParsedRolloutUsage(
                    eventDate: eventDate,
                    fiveHour: fiveHour,
                    weekly: weekly,
                    creditsBalance: creditsBalance,
                    inputTokens: inputTokens,
                    cachedInputTokens: cachedTokens,
                    outputTokens: outputTokens,
                    totalTokens: totalTokens,
                    hasRateLimits: hasRateLimits
                )
            }
        }
        return nil
    }

    private static func memmemSlice(_ haystack: Data.SubSequence, needle: StaticString) -> Bool {
        let needleLen = needle.utf8CodeUnitCount
        guard haystack.count >= needleLen else { return false }
        return haystack.withUnsafeBytes { hBuf in
            guard let hBase = hBuf.baseAddress else { return false }
            return Darwin.memmem(hBase, hBuf.count, needle.utf8Start, needleLen) != nil
        }
    }

    // MARK: - Persistent History (`~/.termbridge/quota-history.jsonl`)

    static func readHistoryEntries(from url: URL) -> [ModelQuotaHistoryEntry] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8), !raw.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        var entries: [ModelQuotaHistoryEntry] = []
        for line in raw.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let decoded = try? decoder.decode(ModelQuotaHistoryEntry.self, from: data) else {
                continue
            }
            entries.append(decoded)
        }
        return entries
    }

    private static func persistHistory(entries: [ModelQuotaHistoryEntry], to url: URL) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let trimmed = entries.count > maxHistoryLines ? Array(entries.suffix(maxHistoryLines)) : entries
        let encoder = JSONEncoder()
        var lines: [String] = []
        lines.reserveCapacity(trimmed.count)
        for item in trimmed {
            if let data = try? encoder.encode(item), let text = String(data: data, encoding: .utf8) {
                lines.append(text)
            }
        }
        let payload = lines.joined(separator: "\n") + "\n"
        guard let outData = payload.data(using: .utf8) else { return }
        try? outData.write(to: url, options: .atomic)
        _ = Darwin.chmod(url.path, mode_t(0o600))
    }

    // MARK: - Utilities

    private static func fileStamp(for url: URL) -> String {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let mtime = values.contentModificationDate else {
            return ""
        }
        let ms = Int64((mtime.timeIntervalSince1970 * 1000.0).rounded())
        return "\(values.fileSize ?? 0):\(ms)"
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func numberAsDouble(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    private static func numberAsInt64(_ any: Any?) -> Int64? {
        if let i = any as? Int64 { return i }
        if let i = any as? Int { return Int64(i) }
        if let n = any as? NSNumber { return n.int64Value }
        if let s = any as? String { return Int64(s) }
        return nil
    }
}
