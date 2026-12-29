import AppKit
import SwiftUI

/// Compact macOS-native popover editor anchored right at the trigger that opened it
/// ("新建分组" / "编辑分组"). Zero nested card chrome and zero filler subtitles.
struct MacProjectEditorPopover: View {
    let isLocalHost: Bool
    let availableAgents: [AgentRecord]
    let availableDirectories: [String]
    let availableWorkspaces: [String]
    let onSave: (MacProjectDraft) -> String?
    let onDelete: ((String) -> Void)?
    let onDismiss: () -> Void

    @State private var draft: MacProjectDraft
    @State private var showIconColorPicker = false
    @State private var confirmDelete = false
    @State private var errorMessage: String?
    @FocusState private var nameFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    init(
        draft: MacProjectDraft,
        isLocalHost: Bool,
        availableAgents: [AgentRecord],
        availableDirectories: [String],
        availableWorkspaces: [String],
        onSave: @escaping (MacProjectDraft) -> String?,
        onDelete: ((String) -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        _draft = State(initialValue: draft)
        self.isLocalHost = isLocalHost
        self.availableAgents = availableAgents
        self.availableDirectories = availableDirectories
        self.availableWorkspaces = availableWorkspaces
        self.onSave = onSave
        self.onDelete = onDelete
        self.onDismiss = onDismiss
    }

    private var isEditing: Bool { draft.id != nil }
    private var accentColor: Color { MacProjectAccentPalette.color(for: draft.color, scheme: colorScheme) }
    private var canSave: Bool { !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            nameAndAppearanceRow
            if showIconColorPicker {
                iconColorTray
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            hairline
            matchingRulesSection
            if !availableAgents.isEmpty {
                hairline
                sessionPickerSection
            }
            hairline
            notesField
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footerRow
        }
        .padding(14)
        .frame(width: 344)
        .onAppear {
            DispatchQueue.main.async { nameFocused = true }
        }
        .onExitCommand { onDismiss() }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text(isEditing ? "编辑分组" : "新建分组")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer()
            Button {
                draft.pinned.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: draft.pinned ? "pin.fill" : "pin")
                        .font(.system(size: 10.5, weight: .medium))
                    Text("置顶")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(draft.pinned ? accentColor : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(draft.pinned ? accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12) : Color.primary.opacity(0.05))
                )
            }
            .buttonStyle(.plain)
            .help(draft.pinned ? "取消置顶" : "置顶该分组")
        }
    }

    private var nameAndAppearanceRow: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    showIconColorPicker.toggle()
                }
            } label: {
                Image(systemName: ProjectRecord.sfSymbolName(for: draft.icon))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(accentColor)
                    .frame(width: 30, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(accentColor.opacity(showIconColorPicker ? 0.55 : 0.20), lineWidth: 0.75)
                    )
            }
            .buttonStyle(.plain)
            .help("选择图标与颜色")

            TextField("分组名称", text: $draft.name)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13))
                .focused($nameFocused)
                .onSubmit(submit)
        }
    }

    private var iconColorTray: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                ForEach(ProjectRecord.curatedColors, id: \.self) { colorKey in
                    let swatch = MacProjectAccentPalette.color(for: colorKey, scheme: colorScheme)
                    let selected = draft.color == colorKey
                    Button {
                        draft.color = colorKey
                    } label: {
                        Circle()
                            .fill(swatch)
                            .frame(width: 16, height: 16)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(selected ? 0.85 : 0), lineWidth: 1.5)
                                    .padding(-2.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(colorKey)
                }
                Spacer()
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 8), spacing: 4) {
                ForEach(ProjectRecord.curatedIcons, id: \.self) { iconKey in
                    let selected = draft.icon == iconKey
                    Button {
                        draft.icon = iconKey
                    } label: {
                        Image(systemName: ProjectRecord.sfSymbolName(for: iconKey))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(selected ? accentColor : .secondary)
                            .frame(width: 32, height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(selected ? accentColor.opacity(colorScheme == .dark ? 0.22 : 0.13) : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(iconKey)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var matchingRulesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("目录")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 38, alignment: .leading)
                TextField("~/code/project", text: $draft.cwd)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                if !availableDirectories.isEmpty {
                    Menu {
                        ForEach(availableDirectories, id: \.self) { dir in
                            Button(dir) { draft.cwd = dir }
                        }
                        if !draft.cwd.isEmpty {
                            Divider()
                            Button("清空目录") { draft.cwd = "" }
                        }
                    } label: {
                        Image(systemName: "chevron.down.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("选择已有目录")
                }
                if isLocalHost {
                    Button(action: pickLocalDirectory) {
                        Image(systemName: "folder")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("从访达选择目录")
                }
            }

            HStack(spacing: 6) {
                Text("工作区")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 38, alignment: .leading)
                TextField("Herdr 工作区名（可选）", text: $draft.workspace)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                if !availableWorkspaces.isEmpty {
                    Menu {
                        ForEach(availableWorkspaces, id: \.self) { ws in
                            Button(ws) { draft.workspace = ws }
                        }
                        if !draft.workspace.isEmpty {
                            Divider()
                            Button("清空工作区") { draft.workspace = "" }
                        }
                    } label: {
                        Image(systemName: "chevron.down.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("选择活跃工作区")
                }
            }
        }
    }

    private var sessionPickerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("固定会话")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if !draft.sessionIds.isEmpty {
                    Text("\(draft.sessionIds.count) 已选")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(availableAgents) { agent in
                        let selected = draft.sessionIds.contains(agent.sessionId)
                        Button {
                            toggleSession(agent.sessionId)
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(selected ? accentColor : .secondary.opacity(0.55))
                                Text(agent.displayName)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .lineLimit(1)
                                if let runtime = agent.agent, !runtime.isEmpty {
                                    Text(runtime)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary.opacity(0.70))
                                }
                                Spacer(minLength: 4)
                                if agent.needsAttention {
                                    Circle().fill(Color.red).frame(width: 5, height: 5)
                                } else if agent.isWorking {
                                    Circle().fill(Color.blue).frame(width: 5, height: 5)
                                }
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(selected ? accentColor.opacity(colorScheme == .dark ? 0.14 : 0.08) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 136)
        }
    }

    private var notesField: some View {
        TextField("备注（供 Global 助手识别项目上下文，可选）", text: $draft.notes, axis: .vertical)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12))
            .lineLimit(2...3)
    }

    private var footerRow: some View {
        HStack(spacing: 8) {
            if let id = draft.id, let onDelete {
                if confirmDelete {
                    Button("确认删除", role: .destructive) {
                        onDelete(id)
                        onDismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    Button("删除分组", role: .destructive) {
                        confirmDelete = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.red.opacity(0.88))
                }
            }
            Spacer()
            Button("取消", action: onDismiss)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            Button(isEditing ? "保存" : "创建", action: submit)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSave)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.top, 2)
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.07))
            .frame(height: 0.5)
    }

    private func toggleSession(_ sessionID: String) {
        if let idx = draft.sessionIds.firstIndex(of: sessionID) {
            draft.sessionIds.remove(at: idx)
        } else {
            draft.sessionIds.append(sessionID)
        }
    }

    private func pickLocalDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择目录"
        if panel.runModal() == .OK, let url = panel.url {
            let home = NSHomeDirectory()
            if url.path == home { draft.cwd = "~" }
            else if url.path.hasPrefix(home + "/") { draft.cwd = "~" + url.path.dropFirst(home.count) }
            else { draft.cwd = url.path }
        }
    }

    private func submit() {
        guard canSave else { return }
        if let error = onSave(draft) {
            errorMessage = error
        } else {
            onDismiss()
        }
    }
}
