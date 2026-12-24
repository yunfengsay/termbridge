import SwiftUI

enum ProjectAccentPalette {
  static func color(for key: String, scheme: ColorScheme) -> Color {
    let dark = scheme == .dark
    switch key.lowercased() {
    case "rose", "pink", "red":
      return dark
        ? Color(red: 0.90, green: 0.56, blue: 0.65)
        : Color(red: 0.78, green: 0.43, blue: 0.52)
    case "purple", "violet":
      return dark
        ? Color(red: 0.66, green: 0.56, blue: 0.90)
        : Color(red: 0.48, green: 0.38, blue: 0.72)
    case "indigo":
      return dark
        ? Color(red: 0.54, green: 0.58, blue: 0.90)
        : Color(red: 0.36, green: 0.40, blue: 0.73)
    case "teal", "cyan", "mint":
      return dark
        ? Color(red: 0.37, green: 0.74, blue: 0.79)
        : Color(red: 0.19, green: 0.56, blue: 0.62)
    case "green":
      return dark
        ? Color(red: 0.41, green: 0.73, blue: 0.54)
        : Color(red: 0.24, green: 0.55, blue: 0.37)
    case "amber", "orange", "yellow":
      return dark
        ? Color(red: 0.91, green: 0.65, blue: 0.33)
        : Color(red: 0.77, green: 0.49, blue: 0.17)
    case "slate", "gray", "grey":
      return dark
        ? Color(red: 0.61, green: 0.66, blue: 0.72)
        : Color(red: 0.40, green: 0.45, blue: 0.51)
    default: // blue
      return dark
        ? Color(red: 0.42, green: 0.65, blue: 0.96)
        : Color(red: 0.23, green: 0.48, blue: 0.84)
    }
  }
}

private enum ProjectListFilter: String, CaseIterable {
  case all
  case pinned
  case active

  var title: String {
    switch self {
    case .all: return "全部项目"
    case .pinned: return "仅已置顶"
    case .active: return "仅活跃中"
    }
  }
}

private enum ProjectListSort: String, CaseIterable {
  case recent
  case name

  var title: String {
    switch self {
    case .recent: return "按最近活跃"
    case .name: return "按名称排序"
    }
  }
}

/// Optional Projects home screen matching the clean borderless iOS style:
/// pinned section on top, tinted outline SF Symbol icons, compact right-aligned relative times,
/// inline search/filter glass capsule, and floating `+ 新建项目` pill action.
struct ProjectsPane: View {
  @Environment(\.colorScheme) private var colorScheme
  @ObservedObject var model: SessionListViewModel
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue

  @State private var searchQuery = ""
  @State private var showSearch = false
  @State private var filter: ProjectListFilter = .all
  @State private var sort: ProjectListSort = .recent
  @State private var showCreateSheet = false
  @State private var editingProject: ProjectRecord?
  @State private var deleteCandidate: ProjectRecord?

  let openProject: (ProjectRecord) -> Void

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  private var assignedSessionsMap: [String: [SessionInfo]] {
    ProjectRecord.assignSessions(projects: model.projects, sessions: model.sessions)
  }

  private var filteredProjects: [ProjectRecord] {
    let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let grouped = assignedSessionsMap
    let base = model.projects.filter { project in
      switch filter {
      case .all: break
      case .pinned:
        if !project.pinned { return false }
      case .active:
        let matched = grouped[project.id] ?? []
        let hasLive = project.activeSessionCount > 0
          || project.attentionSessionCount > 0
          || matched.contains(where: \.isActiveOrAttention)
        if !hasLive { return false }
      }
      if query.isEmpty { return true }
      let haystack = [project.name, project.cwd ?? "", project.workspace ?? "", project.notes ?? ""]
        .joined(separator: " ")
        .lowercased()
      return haystack.contains(query)
    }

    return base.sorted { lhs, rhs in
      if lhs.pinned != rhs.pinned { return lhs.pinned }
      switch sort {
      case .recent:
        let lhsMs = lhs.effectiveActivityMs(sessions: model.sessions, among: model.projects)
        let rhsMs = rhs.effectiveActivityMs(sessions: model.sessions, among: model.projects)
        if lhsMs != rhsMs { return lhsMs > rhsMs }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
      case .name:
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
      }
    }
  }

  private var pinnedProjects: [ProjectRecord] {
    filteredProjects.filter(\.pinned)
  }

  private var unpinnedProjects: [ProjectRecord] {
    filteredProjects.filter { !$0.pinned }
  }

  var body: some View {
    ZStack(alignment: .bottomTrailing) {
      contentBody
        .background(theme.appBackground)

      if model.isConnected {
        Button {
          showCreateSheet = true
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "plus")
              .font(.system(size: 14, weight: .semibold))
            Text("新建项目")
              .font(.system(size: 15, weight: .semibold))
          }
          .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
          .padding(.horizontal, 18)
          .padding(.vertical, 12)
          .background(
            Capsule()
              .fill(colorScheme == .dark ? Color.white : Color(white: 0.10))
          )
          .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.16), radius: 12, y: 5)
        }
        .buttonStyle(.plain)
        .padding(.trailing, 18)
        .padding(.bottom, 16)
        .accessibilityIdentifier("projects-create-fab")
      }
    }
    .navigationTitle("项目")
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(theme.appChrome, for: .navigationBar)
    .toolbarBackground(.visible, for: .navigationBar)
    .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        Button {
          withAnimation(.snappy(duration: 0.22)) {
            showSearch.toggle()
            if !showSearch { searchQuery = "" }
          }
        } label: {
          Image(systemName: showSearch ? "xmark" : "magnifyingglass")
        }
        .accessibilityLabel(showSearch ? "关闭搜索" : "搜索项目")

        Menu {
          Section("筛选") {
            ForEach(ProjectListFilter.allCases, id: \.self) { option in
              Button {
                filter = option
              } label: {
                if filter == option {
                  Label(option.title, systemImage: "checkmark")
                } else {
                  Text(option.title)
                }
              }
            }
          }
          Section("排序") {
            ForEach(ProjectListSort.allCases, id: \.self) { option in
              Button {
                sort = option
              } label: {
                if sort == option {
                  Label(option.title, systemImage: "checkmark")
                } else {
                  Text(option.title)
                }
              }
            }
          }
          Divider()
          Button("刷新项目", systemImage: "arrow.clockwise") {
            model.refreshProjects(includeSuggestions: true)
          }
        } label: {
          ZStack(alignment: .topTrailing) {
            Image(systemName: "line.3.horizontal.decrease")
            if filter != .all {
              Circle()
                .fill(theme.appAccent)
                .frame(width: 6, height: 6)
                .offset(x: 3, y: -2)
            }
          }
        }
        .accessibilityLabel("筛选与排序")
      }
    }
    .sheet(isPresented: $showCreateSheet) {
      ProjectEditorSheet(model: model, existing: nil)
    }
    .sheet(item: $editingProject) { project in
      ProjectEditorSheet(model: model, existing: project)
    }
    .alert(
      "删除项目？",
      isPresented: Binding(
        get: { deleteCandidate != nil },
        set: { if !$0 { deleteCandidate = nil } }
      ),
      presenting: deleteCandidate
    ) { project in
      Button("删除", role: .destructive) {
        model.deleteProject(project)
        deleteCandidate = nil
      }
      Button("取消", role: .cancel) { deleteCandidate = nil }
    } message: { project in
      Text("仅移除「\(project.name)」的 TermBridge 项目记录，本地目录和运行中的会话不会受影响。")
    }
    .alert(
      "项目操作失败",
      isPresented: Binding(
        get: { model.projectError != nil },
        set: { if !$0 { model.projectError = nil } }
      )
    ) {
      Button("好", role: .cancel) { model.projectError = nil }
    } message: {
      Text(model.projectError ?? "")
    }
    .onAppear {
      if model.isConnected && !model.hasLoadedProjects {
        model.refreshProjects(includeSuggestions: true)
      }
    }
  }

  @ViewBuilder
  private var contentBody: some View {
    VStack(spacing: 0) {
      if showSearch {
        HStack(spacing: 8) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 14))
            .foregroundStyle(.secondary)
          TextField("搜索项目名称、路径或备忘", text: $searchQuery)
            .textFieldStyle(.plain)
            .font(.system(size: 15))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
          if !searchQuery.isEmpty {
            Button {
              searchQuery = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(theme.appSurface)
        )
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
      }

      if !model.isConnected && model.projects.isEmpty {
        ScrollView {
          ContentUnavailableView(
            "未连接",
            systemImage: "wifi.slash",
            description: Text(model.connectionLabel)
          )
          .frame(maxWidth: .infinity, minHeight: 340)
        }
        .refreshable {
          model.refresh()
          model.refreshProjects(includeSuggestions: true)
        }
      } else if !model.hasLoadedProjects && model.projects.isEmpty {
        ProgressView("正在加载项目…")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if model.projects.isEmpty {
        ScrollView {
          ContentUnavailableView {
            Label("暂无项目", systemImage: "folder")
          } actions: {
            Button("新建项目") { showCreateSheet = true }
              .buttonStyle(.borderedProminent)
          }
          .frame(maxWidth: .infinity, minHeight: 360)
        }
        .refreshable { model.refreshProjects(includeSuggestions: true) }
      } else if filteredProjects.isEmpty {
        ScrollView {
          ContentUnavailableView {
            Label("没有匹配的项目", systemImage: "magnifyingglass")
          } actions: {
            Button("重置筛选") {
              searchQuery = ""
              filter = .all
            }
            .buttonStyle(.bordered)
          }
          .frame(maxWidth: .infinity, minHeight: 340)
        }
        .refreshable { model.refreshProjects(includeSuggestions: true) }
      } else {
        List {
          if !pinnedProjects.isEmpty {
            Section {
              ForEach(pinnedProjects) { project in
                projectRow(project)
              }
            } header: {
              Text("已置顶")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .textCase(nil)
                .padding(.top, 2)
                .padding(.bottom, 2)
            }
          }

          if !unpinnedProjects.isEmpty {
            Section {
              ForEach(unpinnedProjects) { project in
                projectRow(project)
              }
            }
          }

          // Bottom breathing space so the last row clears the floating FAB cleanly.
          Color.clear
            .frame(height: 68)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable {
          model.refresh()
          model.refreshProjects(includeSuggestions: true)
        }
      }
    }
  }

  @ViewBuilder
  private func projectRow(_ project: ProjectRecord) -> some View {
    let matched = assignedSessionsMap[project.id] ?? []
    let hasAttention = matched.contains(where: \.needsAttention)
    let hasWorking = matched.contains(where: \.isWorking)

    ProjectRowView(
      project: project,
      relativeTime: project.relativeTimeText(sessions: model.sessions, among: model.projects),
      hasAttention: hasAttention,
      hasWorking: hasWorking,
      onOpen: { openProject(project) }
    )
    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    .listRowBackground(theme.appBackground)
    .listRowSeparator(.hidden)
    .swipeActions(edge: .leading, allowsFullSwipe: true) {
      Button(project.pinned ? "取消置顶" : "置顶", systemImage: project.pinned ? "pin.slash" : "pin") {
        model.toggleProjectPin(project)
      }
      .tint(.indigo)
    }
    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
      Button("删除", systemImage: "trash", role: .destructive) {
        deleteCandidate = project
      }
      Button("编辑", systemImage: "pencil") {
        editingProject = project
      }
      .tint(.blue)
    }
    .contextMenu {
      Button("打开项目", systemImage: "arrow.right.circle") {
        openProject(project)
      }
      Button(project.pinned ? "取消置顶" : "置顶", systemImage: project.pinned ? "pin.slash" : "pin") {
        model.toggleProjectPin(project)
      }
      Button("编辑项目", systemImage: "pencil") {
        editingProject = project
      }
      Divider()
      Button("删除项目", systemImage: "trash", role: .destructive) {
        deleteCandidate = project
      }
    }
  }
}

private struct ProjectRowView: View {
  @Environment(\.colorScheme) private var colorScheme
  let project: ProjectRecord
  let relativeTime: String
  let hasAttention: Bool
  let hasWorking: Bool
  let onOpen: () -> Void

  var body: some View {
    Button(action: onOpen) {
      HStack(spacing: 14) {
        Image(systemName: ProjectRecord.sfSymbolName(for: project.icon))
          .font(.system(size: 19, weight: .regular))
          .foregroundStyle(ProjectAccentPalette.color(for: project.color, scheme: colorScheme))
          .frame(width: 26, height: 26, alignment: .center)

        HStack(spacing: 7) {
          Text(project.name)
            .font(.system(size: 16.5, weight: .regular))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if hasAttention {
            Circle()
              .fill(Color.red)
              .frame(width: 6.5, height: 6.5)
          } else if hasWorking {
            Circle()
              .fill(Color.blue)
              .frame(width: 6.5, height: 6.5)
          }
        }

        Spacer(minLength: 12)

        if !relativeTime.isEmpty {
          Text(relativeTime)
            .font(.system(size: 13.5))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
        }
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 13)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

// MARK: - Create / Edit Project Sheet

struct ProjectEditorSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @ObservedObject var model: SessionListViewModel
  let existing: ProjectRecord?

  @State private var name: String
  @State private var icon: String
  @State private var color: String
  @State private var pinned: Bool
  @State private var cwd: String
  @State private var workspace: String
  @State private var notes: String
  @State private var createDirectory = false
  @State private var isSaving = false
  @State private var localError: String?
  @State private var showDeleteConfirm = false

  init(model: SessionListViewModel, existing: ProjectRecord?) {
    self.model = model
    self.existing = existing
    _name = State(initialValue: existing?.name ?? "")
    _icon = State(initialValue: existing?.icon ?? "folder")
    _color = State(initialValue: existing?.color ?? "blue")
    _pinned = State(initialValue: existing?.pinned ?? false)
    _cwd = State(initialValue: existing?.cwd ?? "")
    _workspace = State(initialValue: existing?.workspace ?? "")
    _notes = State(initialValue: existing?.notes ?? "")
  }

  private var trimmedName: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var trimmedCwd: String {
    cwd.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var knownWorkspaces: [String] {
    var set = Set(model.availableProjectWorkspaces)
    for session in model.sessions {
      if let ws = session.workspace?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty {
        set.insert(ws)
      }
    }
    return set.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  private var showCreateDirectoryToggle: Bool {
    guard !trimmedCwd.isEmpty else { return false }
    let normalized = ProjectRecord.normalizePath(trimmedCwd)
    let matchesKnown = model.availableProjectDirectories.contains {
      ProjectRecord.normalizePath($0) == normalized
    }
    return !matchesKnown
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          HStack(spacing: 12) {
            Image(systemName: ProjectRecord.sfSymbolName(for: icon))
              .font(.system(size: 20, weight: .medium))
              .foregroundStyle(ProjectAccentPalette.color(for: color, scheme: colorScheme))
              .frame(width: 34, height: 34)
              .background(
                ProjectAccentPalette.color(for: color, scheme: colorScheme).opacity(0.13),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
              )

            TextField("项目名称", text: $name)
              .font(.system(size: 16, weight: .medium))
          }
          .padding(.vertical, 2)

          Toggle("置顶到顶部", isOn: $pinned)
        }

        Section("图标与颜色") {
          HStack(spacing: 12) {
            ForEach(ProjectRecord.curatedColors, id: \.self) { key in
              let swatch = ProjectAccentPalette.color(for: key, scheme: colorScheme)
              Button {
                color = key
              } label: {
                ZStack {
                  Circle()
                    .fill(swatch)
                    .frame(width: 24, height: 24)
                  if color == key {
                    Circle()
                      .strokeBorder(Color.primary, lineWidth: 2)
                      .frame(width: 31, height: 31)
                  }
                }
                .frame(maxWidth: .infinity)
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.vertical, 4)

          LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 10) {
            ForEach(ProjectRecord.curatedIcons, id: \.self) { key in
              let selected = icon == key
              let accent = ProjectAccentPalette.color(for: color, scheme: colorScheme)
              Button {
                icon = key
              } label: {
                Image(systemName: ProjectRecord.sfSymbolName(for: key))
                  .font(.system(size: 17, weight: selected ? .semibold : .regular))
                  .foregroundStyle(selected ? accent : .secondary)
                  .frame(width: 38, height: 38)
                  .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                      .fill(selected ? accent.opacity(0.15) : Color.clear)
                  )
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.vertical, 4)
        }

        Section("关联目录与工作区（可选）") {
          HStack {
            TextField("Mac 目录，例如 ~/code/my-app", text: $cwd)
              .font(.system(size: 14, design: .monospaced))
              .autocorrectionDisabled()
              .textInputAutocapitalization(.never)
            if !model.availableProjectDirectories.isEmpty {
              Menu {
                ForEach(model.availableProjectDirectories, id: \.self) { dir in
                  Button(dir) {
                    cwd = dir
                    if trimmedName.isEmpty {
                      name = (dir as NSString).lastPathComponent
                    }
                  }
                }
                if !cwd.isEmpty {
                  Divider()
                  Button("清除目录", role: .destructive) { cwd = "" }
                }
              } label: {
                Image(systemName: "folder.badge.plus")
              }
            }
          }

          if showCreateDirectoryToggle {
            Toggle("目录不存在时自动创建", isOn: $createDirectory)
          }

          HStack {
            TextField("Herdr / Rex 工作区名（可选）", text: $workspace)
              .autocorrectionDisabled()
              .textInputAutocapitalization(.never)
            if !knownWorkspaces.isEmpty {
              Menu {
                ForEach(knownWorkspaces, id: \.self) { ws in
                  Button(ws) { workspace = ws }
                }
                if !workspace.isEmpty {
                  Divider()
                  Button("清除工作区", role: .destructive) { workspace = "" }
                }
              } label: {
                Image(systemName: "rectangle.stack")
              }
            }
          }
        }

        Section("项目备忘（同步给 Global）") {
          TextEditor(text: $notes)
            .frame(minHeight: 84)
            .font(.system(size: 14.5))
        }

        if let localError {
          Section {
            Text(localError)
              .font(.footnote)
              .foregroundStyle(.red)
          }
        }

        if existing != nil {
          Section {
            Button("删除项目", role: .destructive) {
              showDeleteConfirm = true
            }
          }
        }
      }
      .navigationTitle(existing == nil ? "新建项目" : "编辑项目")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("取消") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(isSaving ? "保存中…" : "保存") {
            save()
          }
          .fontWeight(.semibold)
          .disabled(trimmedName.isEmpty || isSaving)
        }
      }
      .alert("删除项目？", isPresented: $showDeleteConfirm) {
        Button("删除", role: .destructive) {
          if let existing {
            model.deleteProject(existing)
          }
          dismiss()
        }
        Button("取消", role: .cancel) {}
      } message: {
        Text("仅移除项目记录，不会删除本地文件或关闭会话。")
      }
      .onAppear {
        if model.availableProjectDirectories.isEmpty && model.isConnected {
          model.refreshProjects(includeSuggestions: true)
        }
      }
    }
  }

  private func save() {
    guard !trimmedName.isEmpty else { return }
    isSaving = true
    localError = nil
    model.saveProject(
      id: existing?.id,
      name: trimmedName,
      icon: icon,
      color: color,
      pinned: pinned,
      cwd: trimmedCwd.isEmpty ? nil : trimmedCwd,
      workspace: workspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? nil : workspace.trimmingCharacters(in: .whitespacesAndNewlines),
      notes: notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? nil : notes.trimmingCharacters(in: .whitespacesAndNewlines),
      createDirectory: showCreateDirectoryToggle && createDirectory
    ) { result in
      isSaving = false
      switch result {
      case .success:
        dismiss()
      case .failure(let error):
        localError = error.localizedDescription
      }
    }
  }
}

// MARK: - Project Detail Screen

struct ProjectDetailView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var model: SessionListViewModel
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue

  let projectID: String
  let openSession: (SessionInfo) -> Void
  let createSession: (String, String?, String) -> Void
  let askGlobal: (ProjectRecord) -> Void
  let openReview: (ReviewRoute) -> Void
  let killSession: (SessionInfo) -> Void

  @State private var showEditor = false
  @State private var showFileBrowser = false
  @State private var showSessionPicker = false
  @State private var showDeleteConfirm = false

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  private var project: ProjectRecord? {
    model.project(withID: projectID)
  }

  var body: some View {
    Group {
      if let project {
        detailBody(for: project)
      } else {
        ContentUnavailableView("项目已移除", systemImage: "folder.badge.questionmark")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(theme.appBackground)
      }
    }
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(theme.appChrome, for: .navigationBar)
    .toolbarBackground(.visible, for: .navigationBar)
    .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
    .toolbar {
      if let project {
        ToolbarItem(placement: .principal) {
          HStack(spacing: 6) {
            Image(systemName: ProjectRecord.sfSymbolName(for: project.icon))
              .font(.system(size: 14, weight: .medium))
              .foregroundStyle(ProjectAccentPalette.color(for: project.color, scheme: colorScheme))
            Text(project.name)
              .font(.headline)
              .lineLimit(1)
          }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
          Button {
            model.toggleProjectPin(project)
          } label: {
            Image(systemName: project.pinned ? "pin.fill" : "pin")
          }
          .accessibilityLabel(project.pinned ? "取消置顶" : "置顶项目")

          Button {
            showEditor = true
          } label: {
            Image(systemName: "pencil")
          }
          .accessibilityLabel("编辑项目")
        }
      }
    }
    .sheet(isPresented: $showEditor) {
      if let project {
        ProjectEditorSheet(model: model, existing: project)
      }
    }
    .sheet(isPresented: $showFileBrowser) {
      if let project {
        ProjectFileBrowserSheet(model: model, project: project)
      }
    }
    .sheet(isPresented: $showSessionPicker) {
      if let project {
        ProjectSessionPickerSheet(model: model, project: project)
      }
    }
    .alert("删除项目？", isPresented: $showDeleteConfirm) {
      Button("删除", role: .destructive) {
        if let project {
          model.deleteProject(project)
        }
        dismiss()
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text("仅移除项目记录，本地文件与会话不受影响。")
    }
  }

  @ViewBuilder
  private func detailBody(for project: ProjectRecord) -> some View {
    let matchedSessions = model.sessions(for: project)
    let availableAgents = ["shell"] + model.agents.filter { $0 != "shell" }
    let reviewSessionID: String? = matchedSessions.first?.sessionID ?? (project.cwd != nil ? "project:\(project.id)" : nil)

    List {
      // Quick actions row
      Section {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 10) {
            Menu {
              ForEach(availableAgents, id: \.self) { agent in
                Button(agent == "shell" ? "Shell" : agent) {
                  let label = agent == "shell" ? project.name : "\(agent) · \(project.name)"
                  createSession(agent, project.cwd, label)
                }
              }
            } label: {
              actionChipLabel("新开 Agent", systemImage: "plus", prominent: true)
            }
            .disabled(!model.isConnected)

            Button {
              askGlobal(project)
            } label: {
              actionChipLabel("问 Global", systemImage: "sparkles", prominent: false)
            }

            if let reviewSessionID {
              Button {
                openReview(ReviewRoute(
                  sessionID: reviewSessionID,
                  displayName: project.name,
                  mode: .files,
                  profileID: model.activeProfile.profileID
                ))
              } label: {
                actionChipLabel("代码改动", systemImage: "doc.text.magnifyingglass", prominent: false)
              }
            }

            if project.cwd != nil {
              Button {
                showFileBrowser = true
              } label: {
                actionChipLabel("浏览文件", systemImage: "folder", prominent: false)
              }
            }

            Button {
              showSessionPicker = true
            } label: {
              actionChipLabel("调整会话", systemImage: "checklist", prominent: false)
            }
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 6)
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
        .listRowBackground(theme.appBackground)
        .listRowSeparator(.hidden)

        if project.cwd != nil || project.workspace != nil {
          VStack(alignment: .leading, spacing: 4) {
            if let cwd = project.cwd {
              Label(cwd, systemImage: "folder")
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            if let ws = project.workspace {
              Label(ws, systemImage: "rectangle.stack")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
          .padding(.horizontal, 16)
          .padding(.bottom, 6)
          .listRowInsets(EdgeInsets())
          .listRowBackground(theme.appBackground)
          .listRowSeparator(.hidden)
        }
      }

      // Live matched sessions
      Section {
        if matchedSessions.isEmpty {
          HStack {
            Text(project.cwd != nil || project.workspace != nil ? "暂无关联会话" : "未绑定目录或工作区")
              .font(.system(size: 14))
              .foregroundStyle(.secondary)
            Spacer()
            if project.cwd == nil && project.workspace == nil {
              Button("绑定") { showEditor = true }
                .font(.system(size: 14, weight: .medium))
            }
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 12)
          .listRowInsets(EdgeInsets())
          .listRowBackground(theme.appBackground)
          .listRowSeparator(.hidden)
        } else {
          ForEach(matchedSessions) { session in
            let rowBg = session.needsAttention ? theme.attentionRowBackground : theme.appBackground
            SessionRowView(
              session: session,
              ringBackground: rowBg,
              onEnter: { openSession(session) },
              onKill: { killSession(session) },
              projects: model.projects,
              onMoveToProject: { target in
                model.assignSession(session.sessionID, to: target)
              }
            )
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowBackground(rowBg)
            .listRowSeparatorTint(theme.appDivider)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 54 }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
              if project.sessionIds.contains(session.sessionID) {
                Button("移出项目", systemImage: "folder.badge.minus") {
                  model.detachSession(session.sessionID, from: project)
                }
                .tint(.orange)
              }
              if !session.isHerdr {
                Button("终止", systemImage: "trash", role: .destructive) {
                  killSession(session)
                }
              }
            }
          }
        }
      } header: {
        Text(matchedSessions.isEmpty ? "会话" : "会话（\(matchedSessions.count)）")
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(.secondary)
          .textCase(nil)
      }

      if let notes = project.notes, !notes.isEmpty {
        Section {
          Text(notes)
            .font(.system(size: 14.5))
            .foregroundStyle(.primary.opacity(0.88))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .listRowInsets(EdgeInsets())
            .listRowBackground(theme.appBackground)
            .listRowSeparator(.hidden)
        } header: {
          Text("项目备忘")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .textCase(nil)
        }
      }
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .background(theme.appBackground)
    .refreshable {
      model.refresh()
      model.refreshProjects(includeSuggestions: false)
    }
  }

  private func actionChipLabel(_ title: String, systemImage: String, prominent: Bool) -> some View {
    HStack(spacing: 6) {
      Image(systemName: systemImage)
        .font(.system(size: 13, weight: .semibold))
      Text(title)
        .font(.system(size: 14, weight: .medium))
    }
    .foregroundStyle(
      prominent
        ? (colorScheme == .dark ? Color.black : Color.white)
        : Color.primary
    )
    .padding(.horizontal, 13)
    .padding(.vertical, 8)
    .background(
      Capsule()
        .fill(
          prominent
            ? (colorScheme == .dark ? Color.white : Color(white: 0.12))
            : theme.appSurface
        )
    )
    .overlay(
      Capsule()
        .strokeBorder(prominent ? Color.clear : theme.appDivider, lineWidth: 0.5)
    )
  }
}

// MARK: - Project Session Assignment Picker Sheet

private struct ProjectSessionPickerSheet: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var model: SessionListViewModel
  let project: ProjectRecord

  @State private var selectedIDs: Set<String>
  @State private var isSaving = false

  init(model: SessionListViewModel, project: ProjectRecord) {
    self.model = model
    self.project = project
    let currentMatched = Set(model.sessions(for: project).map(\.sessionID))
    _selectedIDs = State(initialValue: currentMatched.union(project.sessionIds))
  }

  private var ownerNameBySessionID: [String: String] {
    var result: [String: String] = [:]
    let grouped = model.sessionsByProject()
    for proj in model.projects {
      for s in grouped[proj.id] ?? [] {
        result[s.sessionID] = proj.name
      }
    }
    return result
  }

  var body: some View {
    NavigationStack {
      List(model.sessions) { session in
        let isSelected = selectedIDs.contains(session.sessionID)
        let currentOwner = ownerNameBySessionID[session.sessionID]
        Button {
          if isSelected {
            selectedIDs.remove(session.sessionID)
          } else {
            selectedIDs.insert(session.sessionID)
          }
        } label: {
          HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
              .font(.system(size: 19))
              .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

            VStack(alignment: .leading, spacing: 2) {
              Text(session.primaryTitle)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
              HStack(spacing: 6) {
                if let ws = session.workspace, !ws.isEmpty {
                  Text(ws)
                }
                if let path = session.compactPath {
                  Text(path)
                }
                if let owner = currentOwner, owner != project.name {
                  Text("当前: \(owner)")
                    .foregroundStyle(.orange)
                }
              }
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
            }
            Spacer()
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
      .listStyle(.plain)
      .navigationTitle("调整关联会话")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("取消") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(isSaving ? "保存中…" : "完成") {
            isSaving = true
            model.updateProjectSessions(project, sessionIDs: Array(selectedIDs)) { _ in
              isSaving = false
              dismiss()
            }
          }
          .fontWeight(.semibold)
          .disabled(isSaving)
        }
      }
    }
  }
}

// MARK: - Project Directory Browser Sheet

private struct ProjectFileBrowserSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @ObservedObject var model: SessionListViewModel
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue

  let project: ProjectRecord

  @State private var pathStack: [String] = ["."]
  @State private var entries: [ProjectDirectoryEntry] = []
  @State private var isLoading = true
  @State private var errorMessage: String?
  @State private var previewTarget: ArtifactTarget?

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  private var currentRelPath: String {
    pathStack.last ?? "."
  }

  private var currentTitle: String {
    currentRelPath == "." ? project.name : (currentRelPath as NSString).lastPathComponent
  }

  var body: some View {
    NavigationStack {
      Group {
        if isLoading && entries.isEmpty {
          ProgressView("正在读取目录…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage {
          ContentUnavailableView("无法读取目录", systemImage: "folder.badge.questionmark", description: Text(errorMessage))
            .overlay(alignment: .bottom) {
              Button("重试") { loadCurrent() }
                .buttonStyle(.bordered)
                .padding(.bottom, 36)
            }
        } else if entries.isEmpty {
          ContentUnavailableView("空目录", systemImage: "folder")
        } else {
          List(entries) { entry in
            Button {
              handleTap(entry)
            } label: {
              HStack(spacing: 12) {
                Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                  .foregroundStyle(entry.isDirectory ? theme.appAccent : .secondary)
                  .frame(width: 22)
                Text(entry.name)
                  .font(.system(size: 15))
                  .foregroundStyle(.primary)
                  .lineLimit(1)
                Spacer()
                if entry.isDirectory {
                  Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                }
              }
              .padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .listRowBackground(theme.appBackground)
          }
          .listStyle(.plain)
          .scrollContentBackground(.hidden)
        }
      }
      .background(theme.appBackground)
      .navigationTitle(currentTitle)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if pathStack.count > 1 {
            Button("上一级", systemImage: "chevron.left") {
              pathStack.removeLast()
              loadCurrent()
            }
          } else {
            Button("关闭") { dismiss() }
          }
        }
      }
      .sheet(item: Binding(
        get: { previewTarget.map { ProjectPreviewItem(target: $0) } },
        set: { if $0 == nil { previewTarget = nil } }
      )) { item in
        ArtifactPreviewView(
          settings: model.activeProfile,
          sessionID: "project:\(project.id)",
          target: item.target
        )
      }
      .onAppear { loadCurrent() }
    }
  }

  private func handleTap(_ entry: ProjectDirectoryEntry) {
    let nextPath = currentRelPath == "." ? entry.name : "\(currentRelPath)/\(entry.name)"
    if entry.isDirectory {
      pathStack.append(nextPath)
      loadCurrent()
    } else if let target = ArtifactTarget.parse(nextPath) {
      previewTarget = target
    }
  }

  private func loadCurrent() {
    isLoading = true
    errorMessage = nil
    model.listProjectDirectory(projectID: project.id, relativePath: currentRelPath) { result in
      isLoading = false
      switch result {
      case .success(let listing):
        entries = listing.entries
      case .failure(let error):
        errorMessage = error.localizedDescription
      }
    }
  }
}

private struct ProjectPreviewItem: Identifiable {
  let target: ArtifactTarget
  var id: String { target.rawPath }
}

// MARK: - Frosted Liquid Glass Bottom Root Switcher

struct RootDestinationSwitcherBar: View {
  @Environment(\.colorScheme) private var colorScheme
  let activeDestination: RootSwitcherDestination
  let attentionCount: Int
  let onSelect: (RootSwitcherDestination) -> Void

  enum RootSwitcherDestination: String, CaseIterable {
    case sessions
    case projects
    case global

    var title: String {
      switch self {
      case .sessions: return "会话"
      case .projects: return "项目"
      case .global: return "Global"
      }
    }

    var systemImage: String {
      switch self {
      case .sessions: return "terminal"
      case .projects: return "folder"
      case .global: return "sparkles"
      }
    }
  }

  var body: some View {
    HStack(spacing: 4) {
      ForEach(RootSwitcherDestination.allCases, id: \.self) { destination in
        let selected = destination == activeDestination
        Button {
          onSelect(destination)
        } label: {
          HStack(spacing: 5) {
            ZStack(alignment: .topTrailing) {
              Image(systemName: destination.systemImage)
                .font(.system(size: 14, weight: selected ? .semibold : .regular))
              if destination == .sessions && attentionCount > 0 && !selected {
                Circle()
                  .fill(Color.red)
                  .frame(width: 6, height: 6)
                  .offset(x: 4, y: -2)
              }
            }
            Text(destination.title)
              .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
          }
          .foregroundStyle(selected ? Color.primary : Color.secondary)
          .padding(.horizontal, 16)
          .padding(.vertical, 9)
          .background {
            if selected {
              Capsule()
                .fill(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08))
            }
          }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("root-tab-\(destination.rawValue)")
      }
    }
    .padding(4)
    .background(.ultraThinMaterial, in: Capsule())
    .overlay(
      Capsule()
        .strokeBorder(
          colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
          lineWidth: 0.5
        )
    )
    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.10), radius: 14, y: 5)
    .padding(.bottom, 6)
  }
}
