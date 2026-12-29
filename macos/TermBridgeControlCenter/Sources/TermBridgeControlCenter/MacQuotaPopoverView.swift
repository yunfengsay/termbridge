import SwiftUI

/// Single-line tabular quota telemetry bar for SessionNavigator sidebar and Control Center.
/// Anchors its detail popover directly to the clicked control.
struct MacQuotaStripView: View {
    let state: MacQuotaState
    let onRefresh: () -> Void
    var horizontalPadding: CGFloat = 14
    @State private var showPopover = false
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if state.hasAnyData {
            Button {
                onRefresh()
                showPopover.toggle()
            } label: {
                HStack(spacing: 6) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            if let gemini = state.gemini {
                                providerInlineSummary(
                                    name: "Gemini",
                                    lowestPercent: gemini.lowestRemainingPercent,
                                    segments: geminiSegments(gemini, compact: false)
                                )
                            }
                            if let codex = state.codex {
                                providerInlineSummary(
                                    name: "Codex",
                                    lowestPercent: codex.lowestRemainingPercent,
                                    segments: codexSegments(codex, compact: false)
                                )
                            }
                        }
                        HStack(spacing: 8) {
                            if let gemini = state.gemini {
                                providerInlineSummary(
                                    name: "Gemini",
                                    lowestPercent: gemini.lowestRemainingPercent,
                                    segments: geminiSegments(gemini, compact: true)
                                )
                            }
                            if let codex = state.codex {
                                providerInlineSummary(
                                    name: "Codex",
                                    lowestPercent: codex.lowestRemainingPercent,
                                    segments: codexSegments(codex, compact: true)
                                )
                            }
                        }
                    }
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .opacity(isHovered || showPopover ? 1 : 0.72)
                }
                .padding(.horizontal, horizontalPadding)
                .frame(height: 26)
                .background(
                    Color.primary.opacity(isHovered || showPopover ? (colorScheme == .dark ? 0.07 : 0.045) : 0)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help("查看 Gemini 与 Codex 剩余额度及本地用量记录")
            .accessibilityIdentifier("mac-quota-strip")
            .popover(isPresented: $showPopover, arrowEdge: .top) {
                MacQuotaPopoverView(state: state, onRefresh: onRefresh)
            }
        }
    }

    private func geminiSegments(_ gemini: GeminiQuotaSnapshot, compact: Bool) -> String {
        if compact {
            switch (gemini.fiveHour, gemini.weekly) {
            case let (five?, week?):
                return "\(five.roundedRemaining)%/\(week.roundedRemaining)%"
            case let (five?, nil):
                return "5h \(five.roundedRemaining)%"
            case let (nil, week?):
                return "周 \(week.roundedRemaining)%"
            case (nil, nil):
                return "--"
            }
        }
        var parts: [String] = []
        if let five = gemini.fiveHour { parts.append("5h \(five.roundedRemaining)%") }
        if let week = gemini.weekly { parts.append("周 \(week.roundedRemaining)%") }
        return parts.joined(separator: " · ")
    }

    private func codexSegments(_ codex: CodexQuotaSnapshot, compact: Bool) -> String {
        if compact {
            if let five = codex.fiveHour, let week = codex.weekly {
                let w = week.isResetPassed() ? 100 : week.roundedRemaining
                return "\(five.roundedRemaining)%/\(w)%"
            }
            if let week = codex.weekly {
                return "\(week.isResetPassed() ? 100 : week.roundedRemaining)%"
            }
            if let five = codex.fiveHour {
                return "\(five.roundedRemaining)%"
            }
            if codex.recent7dOutputTokens > 0 {
                return MacQuotaState.formatTokenCount(codex.recent7dOutputTokens)
            }
            return "--"
        }
        var parts: [String] = []
        if let five = codex.fiveHour { parts.append("5h \(five.roundedRemaining)%") }
        if let week = codex.weekly {
            if week.isResetPassed() {
                parts.append("周 100%")
            } else {
                parts.append("周 \(week.roundedRemaining)%")
            }
        } else if codex.recent7dOutputTokens > 0 {
            parts.append("7d \(MacQuotaState.formatTokenCount(codex.recent7dOutputTokens))")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func providerInlineSummary(name: String, lowestPercent: Double?, segments: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(MacQuotaTone.dotColor(remainingPercent: lowestPercent, scheme: colorScheme))
                .frame(width: 5, height: 5)
            Text(name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Text(segments)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(MacQuotaTone.textColor(remainingPercent: lowestPercent))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

struct MacQuotaPopoverView: View {
    let state: MacQuotaState
    let onRefresh: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("模型剩余额度与用量")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("立即刷新本地额度快照")
            }

            if let gemini = state.gemini {
                providerSectionHeader(
                    title: "Gemini",
                    meta: [gemini.compactModelLabel, gemini.planTier == "Google AI Ultra" ? "Ultra" : gemini.planTier]
                        .compactMap { $0 }
                        .joined(separator: " · ")
                )
                VStack(spacing: 7) {
                    if let five = gemini.fiveHour {
                        quotaWindowRow(title: "5 小时", window: five)
                    }
                    if let week = gemini.weekly {
                        quotaWindowRow(title: "周额度", window: week)
                    }
                }
            }

            if state.gemini != nil && state.codex != nil {
                hairline
            }

            if let codex = state.codex {
                providerSectionHeader(
                    title: "Codex",
                    meta: codex.recent7dSessionCount > 0 ? "近 7 天 \(codex.recent7dSessionCount) 个会话" : nil
                )
                VStack(alignment: .leading, spacing: 7) {
                    if let five = codex.fiveHour {
                        quotaWindowRow(title: "5 小时", window: five)
                    }
                    if let week = codex.weekly {
                        quotaWindowRow(title: "周额度", window: week)
                    }
                    if codex.recent7dTotalTokens > 0 {
                        HStack(spacing: 8) {
                            Text("输出 \(MacQuotaState.formatTokenCount(codex.recent7dOutputTokens))")
                            Text("·")
                            Text("总计 \(MacQuotaState.formatTokenCount(codex.recent7dTotalTokens))")
                            if let cachePct = codex.cacheHitPercent {
                                Text("·")
                                Text(String(format: "缓存 %.0f%%", cachePct))
                            }
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                }
            }

            let dedupedHistory = deduplicatedDisplayHistory(state.history)
            if !dedupedHistory.isEmpty {
                hairline
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("本地记录")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Gemini 5h/周 · Codex 周")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    ForEach(dedupedHistory.prefix(6)) { item in
                        HStack(spacing: 6) {
                            Text(Self.timeFormatter.string(from: item.date))
                                .foregroundStyle(.tertiary)
                            Spacer(minLength: 4)
                            Text(formatHistoryGemini(item))
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.quaternary)
                            Text(formatHistoryCodex(item))
                                .foregroundStyle(.secondary)
                        }
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.07))
            .frame(height: 0.5)
    }

    @ViewBuilder
    private func providerSectionHeader(title: String, meta: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
            Spacer(minLength: 4)
            if let meta, !meta.isEmpty {
                Text(meta)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func quotaWindowRow(title: String, window: ModelQuotaWindow) -> some View {
        let resetPassed = window.isResetPassed()
        let displayRemaining = resetPassed ? 100 : window.roundedRemaining
        let displayFraction = resetPassed ? 1.0 : window.clampedRemainingFraction
        VStack(alignment: .leading, spacing: 3.5) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                if let countdown = window.resetCountdownText(), !resetPassed {
                    Text("\(countdown) 后重置")
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                } else if resetPassed {
                    Text("周期已重置")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
                Text("剩余 \(displayRemaining)%")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(MacQuotaTone.textColor(remainingPercent: Double(displayRemaining)))
                    .frame(minWidth: 58, alignment: .trailing)
            }
            GeometryReader { proxy in
                let width = max(0, proxy.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                    Capsule()
                        .fill(MacQuotaTone.barColor(remainingPercent: Double(displayRemaining), scheme: colorScheme))
                        .frame(width: max(displayFraction > 0 ? 3 : 0, width * displayFraction))
                }
            }
            .frame(height: 4)
        }
    }

    private func deduplicatedDisplayHistory(_ entries: [ModelQuotaHistoryEntry]) -> [ModelQuotaHistoryEntry] {
        var result: [ModelQuotaHistoryEntry] = []
        for item in entries {
            if let last = result.last {
                let sameDisplay = formatHistoryGemini(last) == formatHistoryGemini(item)
                    && formatHistoryCodex(last) == formatHistoryCodex(item)
                let closeInTime = abs(last.ts - item.ts) < 25 * 60 * 1_000
                if sameDisplay && closeInTime {
                    continue
                }
            }
            result.append(item)
        }
        return result
    }

    private func formatHistoryGemini(_ item: ModelQuotaHistoryEntry) -> String {
        let five = item.gemini5h.map { "\(Int($0.rounded()))%" } ?? "--"
        let week = item.geminiWeekly.map { "\(Int($0.rounded()))%" } ?? "--"
        return "G \(five)/\(week)"
    }

    private func formatHistoryCodex(_ item: ModelQuotaHistoryEntry) -> String {
        if let week = item.codexWeekly {
            return "C \(Int(week.rounded()))%"
        }
        if let out = item.codex7dOutputTokens {
            return "C \(MacQuotaState.formatTokenCount(out))"
        }
        return "C --"
    }
}

private enum MacQuotaTone {
    static func dotColor(remainingPercent: Double?, scheme: ColorScheme) -> Color {
        guard let pct = remainingPercent else { return .secondary.opacity(0.5) }
        if pct < 8 { return Color(red: 0.86, green: 0.28, blue: 0.26) }
        if pct < 20 { return Color(red: 0.84, green: 0.56, blue: 0.16) }
        return scheme == .dark
            ? Color(red: 0.36, green: 0.72, blue: 0.54)
            : Color(red: 0.22, green: 0.58, blue: 0.40)
    }

    static func barColor(remainingPercent: Double, scheme: ColorScheme) -> Color {
        if remainingPercent < 8 { return Color(red: 0.86, green: 0.28, blue: 0.26) }
        if remainingPercent < 20 { return Color(red: 0.84, green: 0.56, blue: 0.16) }
        return scheme == .dark
            ? Color(red: 0.40, green: 0.64, blue: 0.86)
            : Color(red: 0.24, green: 0.48, blue: 0.74)
    }

    static func textColor(remainingPercent: Double?) -> Color {
        guard let pct = remainingPercent else { return .primary.opacity(0.84) }
        if pct < 8 { return Color(red: 0.84, green: 0.24, blue: 0.24) }
        if pct < 20 { return Color(red: 0.78, green: 0.50, blue: 0.12) }
        return .primary.opacity(0.86)
    }
}
