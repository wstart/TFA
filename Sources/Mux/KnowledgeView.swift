import AppKit
import SwiftUI
import SuperagentCore

// 项目知识库浏览、已完成任务总结卡片、新建/编辑经验弹窗、跨任务经验关联选择器。

struct KnowledgeBrowserView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let search: String
    let showingNewEntry: Binding<Bool>

    @State private var selectedProject: String?
    @State private var selectedTag: String?
    @State private var editingEntry: KnowledgeEntry?
    @State private var expandedIDs: Set<Int64> = []
    @State private var archivedUndo: (id: Int64, title: String)?
    @State private var undoDismissTask: Task<Void, Never>?
    @FocusState private var focusedEntryID: Int64?
    @FocusState private var browserFocused: Bool

    var body: some View {
        let sa = appModel.superagent
        let projects = Self.projects(from: sa.knowledge)
        let tags = Self.topTags(from: sa.knowledge, project: selectedProject)
        let filtered = Self.filter(sa.knowledge, search: search, project: selectedProject, tag: selectedTag, engine: sa.engine)
        let pinned = filtered.filter(\.entry.pinned)
        let regular = filtered.filter { !$0.entry.pinned }
        let filteredEntries = pinned + regular

        ScrollViewReader { proxy in
            ZStack(alignment: .topLeading) {
                Color.clear
                    .frame(width: 0, height: 0)
                    .focusable()
                    .focused($browserFocused)
                    .focusEffectDisabled()
                    .accessibilityHidden(true)
                    .onKeyPress(.downArrow) {
                        guard !Self.isTextInputFocused() else { return .ignored }
                        moveFocus(by: 1, in: filteredEntries, proxy: proxy)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        guard !Self.isTextInputFocused() else { return .ignored }
                        moveFocus(by: -1, in: filteredEntries, proxy: proxy)
                        return .handled
                    }
                    .onKeyPress(.return) {
                        guard !Self.isTextInputFocused(),
                              let id = focusedEntryID,
                              filteredEntries.contains(where: { $0.entry.id == id }) else {
                            return .ignored
                        }
                        toggle(id)
                        return .handled
                    }

                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.xl) {
                        if let e = sa.actionError {
                            Banner(text: e) {
                                Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                                    sa.actionError = nil
                                }
                            }
                            .transition(Theme.Motion.reveal(edge: .top, reduceMotion: reduceMotion))
                        }

                        if let undo = archivedUndo {
                            HStack(spacing: Theme.Space.md) {
                                Image(systemName: "archivebox")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.textSecondary)
                                Text("已归档「\(undo.title)」")
                                    .font(.callout)
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 8)
                                Button("撤销") {
                                    undoDismissTask?.cancel()
                                    undoDismissTask = nil
                                    sa.setKnowledgeArchived(undo.id, archived: false)
                                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                                        archivedUndo = nil
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button {
                                    undoDismissTask?.cancel()
                                    undoDismissTask = nil
                                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                                        archivedUndo = nil
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Theme.textTertiary)
                                        .frame(width: 18, height: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 4))
                                .help("关闭提示")
                                .accessibilityLabel("关闭提示")
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md).stroke(Theme.border, lineWidth: 1))
                            .transition(Theme.Motion.reveal(edge: .top, reduceMotion: reduceMotion))
                        }

                        if sa.unindexedDoneCount > 0 {
                            backfillBanner(count: sa.unindexedDoneCount)
                        }

                        if !sa.knowledge.isEmpty || selectedProject != nil || selectedTag != nil {
                            filterBar(projects: projects, tags: tags)
                        }

                        if sa.knowledge.isEmpty {
                            emptyState
                        } else if filteredEntries.isEmpty {
                            Text("没有匹配当前筛选条件的经验卡片。")
                                .font(Theme.Font.emptyBody)
                                .foregroundStyle(Theme.textTertiary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, Theme.Space.xxxl)
                        } else {
                            if !pinned.isEmpty {
                                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                                    HStack(spacing: Theme.Space.sm) {
                                        Image(systemName: "pin.fill").font(.system(size: 11)).foregroundStyle(Theme.brand)
                                        Text("置顶常驻经验").font(Theme.Font.sectionHeader).foregroundStyle(Theme.textPrimary)
                                        CountBadge(count: pinned.count)
                                        Text("同项目派发新工单时自动附带")
                                            .font(.caption).foregroundStyle(Theme.textTertiary)
                                    }
                                    ForEach(pinned) { kv in
                                        cardRow(kv, in: filteredEntries, proxy: proxy)
                                    }
                                }
                            }

                            if !regular.isEmpty {
                                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                                    HStack(spacing: Theme.Space.sm) {
                                        Text(pinned.isEmpty ? "全部知识沉淀" : "按时间沉淀")
                                            .font(Theme.Font.sectionHeader).foregroundStyle(Theme.textPrimary)
                                        CountBadge(count: regular.count)
                                        if sa.knowledgeRefining {
                                            Text("· 后台正在提炼总结…").font(.caption).foregroundStyle(Theme.textTertiary)
                                        }
                                    }
                                    ForEach(regular) { kv in
                                        cardRow(kv, in: filteredEntries, proxy: proxy)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 24)
                    .frame(maxWidth: 960, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .animation(Theme.Motion.value(Theme.Motion.panel, reduceMotion: reduceMotion), value: archivedUndo?.id)
            .onAppear {
                if !focusRequestedEntry(proxy: proxy) {
                    DispatchQueue.main.async {
                        if !Self.isTextInputFocused(), focusedEntryID == nil {
                            browserFocused = true
                        }
                    }
                }
            }
            .onDisappear {
                undoDismissTask?.cancel()
                undoDismissTask = nil
            }
            .onChange(of: appModel.worklistFocusedKnowledgeID) { _, _ in
                _ = focusRequestedEntry(proxy: proxy)
            }
            .onChange(of: filteredEntries.map(\.entry.id)) { _, visibleIDs in
                if let current = focusedEntryID, !visibleIDs.contains(current) {
                    focusedEntryID = nil
                    if !Self.isTextInputFocused() {
                        browserFocused = true
                    }
                }
            }
        }
        .sheet(item: $editingEntry) { entry in
            KnowledgeEditSheet(existing: entry).environment(appModel)
        }
        .sheet(isPresented: showingNewEntry) {
            KnowledgeEditSheet(existing: nil, initialScope: selectedProject ?? WorkspaceStore.shared.selected?.path ?? "")
                .environment(appModel)
        }
    }

    private func cardRow(
        _ kv: KnowledgeView,
        in entries: [KnowledgeView],
        proxy: ScrollViewProxy
    ) -> some View {
        KnowledgeCardRow(
            view: kv,
            expanded: isExpanded(kv.id),
            focused: $focusedEntryID,
            toggleExpand: { toggle(kv.id) },
            edit: { editingEntry = kv.entry },
            archive: { archiveWithUndo(id: kv.entry.id, title: kv.entry.title, in: entries) },
            moveFocus: { step in moveFocus(by: step, in: entries, proxy: proxy) }
        )
        .id(kv.entry.id)
    }

    private func moveFocus(by step: Int, in entries: [KnowledgeView], proxy: ScrollViewProxy) {
        guard let nextID = Self.nextFocusedEntryID(current: focusedEntryID, in: entries, step: step) else { return }
        focusedEntryID = nextID
        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
            proxy.scrollTo(nextID)
        }
    }

    /// 按界面从上到下的视觉顺序（置顶常驻经验在前，常规沉淀在后）排列过滤后的知识卡片。
    static func orderedEntries(_ entries: [KnowledgeView]) -> [KnowledgeView] {
        let pinned = entries.filter(\.entry.pinned)
        let regular = entries.filter { !$0.entry.pinned }
        return pinned + regular
    }

    /// 计算键盘上下方向键移动后的目标卡片 ID（无焦点时按 ↓ 选中第一张，首尾边界自动夹紧不回绕）。
    static func nextFocusedEntryID(
        current: Int64?,
        in entries: [KnowledgeView],
        step: Int
    ) -> Int64? {
        let ordered = orderedEntries(entries)
        guard !ordered.isEmpty else { return nil }
        guard step != 0 else { return current }
        guard let current, let index = ordered.firstIndex(where: { $0.entry.id == current }) else {
            return ordered.first?.entry.id
        }
        let targetIndex = min(max(0, index + step), ordered.count - 1)
        return ordered[targetIndex].entry.id
    }

    /// 一键将指定经验卡片挂入「我的工作」主管输入框并聚焦。
    @MainActor
    static func sendKnowledgeToSupervisor(entry: KnowledgeEntry, appModel: AppModel) {
        KnowledgeCardRow.sendKnowledgeToSupervisor(entry: entry, appModel: appModel)
    }

    @MainActor
    fileprivate static func isTextInputFocused() -> Bool {
        guard let responder = (NSApp.keyWindow ?? NSApp.mainWindow)?.firstResponder else { return false }
        return responder is NSText
    }

    private func archiveWithUndo(id: Int64, title: String, in entries: [KnowledgeView]) {
        if focusedEntryID == id {
            let remaining = entries.filter { $0.entry.id != id }
            if let idx = entries.firstIndex(where: { $0.entry.id == id }), !remaining.isEmpty {
                let nextIdx = min(idx, remaining.count - 1)
                focusedEntryID = remaining[nextIdx].entry.id
            } else {
                focusedEntryID = nil
            }
        }
        let sa = appModel.superagent
        sa.setKnowledgeArchived(id, archived: true)
        undoDismissTask?.cancel()
        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
            archivedUndo = (id: id, title: title)
        }
        undoDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, archivedUndo?.id == id else { return }
            Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) {
                archivedUndo = nil
            }
            undoDismissTask = nil
        }
    }

    private func isExpanded(_ id: Int64) -> Bool { expandedIDs.contains(id) }
    private func toggle(_ id: Int64) {
        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
            if expandedIDs.contains(id) { expandedIDs.remove(id) } else { expandedIDs.insert(id) }
        }
    }

    @discardableResult
    private func focusRequestedEntry(proxy: ScrollViewProxy? = nil) -> Bool {
        guard let target = appModel.worklistFocusedKnowledgeID else { return false }
        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
            _ = expandedIDs.insert(target)
        }
        focusedEntryID = target
        appModel.worklistFocusedKnowledgeID = nil
        if let proxy {
            Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                proxy.scrollTo(target, anchor: .center)
            }
        }
        DispatchQueue.main.async {
            if !Self.isTextInputFocused() {
                focusedEntryID = target
                if let proxy {
                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }
        }
        return true
    }

    private func backfillBanner(count: Int) -> some View {
        let sa = appModel.superagent
        return HStack(alignment: .center, spacing: Theme.Space.md) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 15))
                .foregroundStyle(Theme.brand)
            VStack(alignment: .leading, spacing: 2) {
                Text("发现 \(count) 个已完成的旧任务还没有总结入库")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("可一键汇总它们的工单成果生成知识卡，并同步到本地 Markdown 目录。")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 8)
            Button("快速汇总") { sa.backfillCompletedTasks(aiRefine: false) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("不调用模型，立即按工单交付和清单生成基础总结卡")
            Button("AI 提炼补齐") { sa.backfillCompletedTasks(aiRefine: true) }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("先立即入库基础总结，再由后台模型逐张提炼高信噪比结论与避坑点")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md).stroke(Theme.border, lineWidth: 1))
    }

    private func filterBar(projects: [String], tags: [String]) -> some View {
        let sa = appModel.superagent
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: Theme.Space.md) {
                Menu {
                    Button {
                        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                            selectedProject = nil
                        }
                    } label: {
                        if selectedProject == nil { Label("全部项目", systemImage: "checkmark") } else { Text("全部项目") }
                    }
                    if !projects.isEmpty { Divider() }
                    ForEach(projects, id: \.self) { p in
                        let name = WorklistSections.projectName(p)
                        Button {
                            Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                                selectedProject = p
                            }
                        } label: {
                            if selectedProject == p { Label(name, systemImage: "checkmark") } else { Text(name) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder").font(.system(size: 11))
                        Text(selectedProject.map(WorklistSections.projectName) ?? "全部项目")
                            .font(.system(size: 12, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(selectedProject == nil ? Theme.textSecondary : Theme.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md).stroke(Theme.border, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                if !tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(tags, id: \.self) { tag in
                                let active = selectedTag == tag
                                Button {
                                    Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                                        selectedTag = active ? nil : tag
                                    }
                                } label: {
                                    Text("#\(tag)")
                                        .font(.system(size: 11, weight: active ? .semibold : .regular))
                                        .foregroundStyle(active ? Theme.onBrand : Theme.textSecondary)
                                        .padding(.horizontal, 8)
                                        .frame(height: 22)
                                        .background(active ? Theme.brand : Theme.surface2, in: Capsule())
                                }
                                .buttonStyle(PaperPressButtonStyle())
                            }
                        }
                    }
                }

                Spacer(minLength: 4)

                Button {
                    let dir = sa.knowledgeBaseDir
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dir)
                } label: {
                    Label("打开目录", systemImage: "folder.badge.gearshape")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                }
                .buttonStyle(.plain)
                .help("在访达中打开本地 Markdown 知识库镜像：\(sa.knowledgeBaseDir.path)")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: Theme.Space.lg) {
            Image(systemName: "books.vertical")
                .font(.system(size: 28))
                .foregroundStyle(Theme.textTertiary)
            Text("知识库还是空的。任务完成后会自动提炼总结沉淀到这里，下次建新任务可直接关联复用。")
                .font(Theme.Font.emptyBody)
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
            HStack(spacing: Theme.Space.md) {
                Button("回到清单") { appModel.worklistTab = .tasks }
                Button {
                    showingNewEntry.wrappedValue = true
                } label: {
                    Label("记一条经验", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Space.xxxl)
    }

    private static func projects(from list: [KnowledgeView]) -> [String] {
        var seen: [String] = []
        for kv in list where !kv.entry.scope.isEmpty && !seen.contains(kv.entry.scope) {
            seen.append(kv.entry.scope)
        }
        return seen.sorted { WorklistSections.projectName($0) < WorklistSections.projectName($1) }
    }

    private static func topTags(from list: [KnowledgeView], project: String?) -> [String] {
        var counts: [String: Int] = [:]
        for kv in list {
            if let project, kv.entry.scope != project { continue }
            for t in kv.entry.tags { counts[t, default: 0] += 1 }
        }
        return counts.sorted { a, b in a.value != b.value ? a.value > b.value : a.key < b.key }
            .prefix(10)
            .map(\.key)
    }

    private static func filter(_ list: [KnowledgeView], search: String, project: String?, tag: String?,
                               engine: SuperagentEngine?) -> [KnowledgeView] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty, let engine,
           let matched = try? engine.searchKnowledgeViews(query: q, preferredScope: project ?? "",
                                                          strictScope: project != nil, tag: tag, limit: 100) {
            return matched
        }
        return list.filter { kv in
            if let project, kv.entry.scope != project { return false }
            if let tag, !kv.entry.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) { return false }
            if !q.isEmpty {
                let hay = ([kv.entry.displayLabel, kv.entry.title, kv.entry.tldr] + kv.entry.outcomes + kv.entry.pitfalls + kv.entry.tags)
                    .joined(separator: "\n").lowercased()
                if !hay.contains(q.lowercased()) { return false }
            }
            return true
        }
    }
}

// MARK: - 知识库单张卡片

struct KnowledgeCardRow: View {
    static let attachKnowledgeNotification = Notification.Name("tfa.composer.attachKnowledge")

    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let view: KnowledgeView
    let expanded: Bool
    @FocusState.Binding var focused: Int64?
    let toggleExpand: () -> Void
    let edit: () -> Void
    let archive: () -> Void
    var moveFocus: (Int) -> Void = { _ in }
    @State private var isHovered = false

    @MainActor
    static func sendKnowledgeToSupervisor(entry: KnowledgeEntry, appModel: AppModel) {
        appModel.openWorklist()
        let trimmedScope = entry.scope.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedScope.isEmpty, appModel.worklistProjectFilter == nil {
            appModel.worklistProjectFilter = trimmedScope
        }
        NotificationCenter.default.post(
            name: attachKnowledgeNotification,
            object: nil,
            userInfo: [
                "id": entry.id,
                "title": entry.title,
                "scope": entry.scope,
            ]
        )
        appModel.focusSupervisorInput()
    }

    var body: some View {
        let sa = appModel.superagent
        let e = view.entry
        let isFocused = focused == e.id
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    if let tid = e.taskID {
                        appModel.openWorklist(task: tid)
                    } else {
                        toggleExpand()
                    }
                } label: {
                    Text(e.displayLabel)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help(e.taskID != nil ? "打开来源任务 \(e.displayLabel)" : "独立经验卡片 \(e.kbLabel)")

                Text(e.title)
                    .font(Theme.Font.rowTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)

                if e.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.brand)
                        .help("已置顶为该项目常驻经验")
                }

                if e.needsRefine {
                    Text("提炼中…")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.textTertiary)
                } else if e.aiRefined {
                    Text("✦ AI 总结")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.textTertiary)
                }

                Spacer(minLength: 8)

                if !e.scope.isEmpty {
                    Text(e.projectName)
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                }

                Button {
                    Self.sendKnowledgeToSupervisor(entry: e, appModel: appModel)
                } label: {
                    Label("发给主管", systemImage: "bubble.left.and.text.bubble.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("将经验 K-\(e.id) 挂入『我的工作』主管输入框并聚焦")

                Button("接着做…") {
                    let ref: KnowledgeRef = e.taskID.map { .task($0) } ?? .knowledge(e.id)
                    appModel.startDerivedTask(scope: e.scope, ref: ref, refTitle: e.title)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("基于这条经验新建后续任务，自动带上项目目录与经验关联")

                Menu {
                    Button(e.pinned ? "取消置顶常驻" : "置顶为项目常驻经验") {
                        sa.setKnowledgePinned(e.id, pinned: !e.pinned)
                    }
                    Button("编辑总结…", action: edit)
                    if e.taskID != nil {
                        Button("重新 AI 提炼") { sa.refineKnowledge(e.id) }
                        Button("查看原任务 \(e.displayLabel)") {
                            if let tid = e.taskID { appModel.openWorklist(task: tid) }
                        }
                    }
                    if !e.mdPath.isEmpty, FileManager.default.fileExists(atPath: e.mdPath) {
                        Button("打开 Markdown 文件") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: e.mdPath))
                        }
                    }
                    Divider()
                    Button("归档隐藏", role: .destructive, action: archive)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(Theme.textSecondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            if !e.tldr.isEmpty {
                if expanded {
                    PaperMarkdownView(
                        text: e.tldr,
                        style: .compact,
                        foregroundOverride: Theme.textSecondary
                    )
                } else {
                    Text(MarkdownPlainText.strip(e.tldr))
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textSecondary)
                        .lineSpacing(3)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !expanded, let firstPitfall = e.pitfalls.first {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.Status.attention)
                        .padding(.top, 2)
                    Text("避坑：\(MarkdownPlainText.strip(firstPitfall))")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }

            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    Hairline()
                    KnowledgeBodySections(entry: e, derivedTasks: view.derivedTasks)
                }
                .transition(Theme.Motion.reveal(edge: .top, reduceMotion: reduceMotion))
            }

            HStack(alignment: .center, spacing: 6) {
                ForEach(e.tags.prefix(5), id: \.self) { tag in
                    Text("#\(tag)")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 4))
                }
                if !view.derivedTasks.isEmpty {
                    Text("被 \(view.derivedTasks.count) 个后续任务关联")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                }
                Spacer(minLength: 4)
                Button(expanded ? "收起详情" : "展开详情") { toggleExpand() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card)
                .stroke(isFocused ? Theme.brand : (e.pinned || isHovered ? Theme.borderStrong : Theme.border), lineWidth: 1)
        )
        .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: isFocused)
        .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .contentShape(Rectangle())
        .onTapGesture {
            focused = e.id
            toggleExpand()
        }
        .focusable()
        .focused($focused, equals: e.id)
        .focusEffectDisabled()
        .onKeyPress(.return) {
            guard !KnowledgeBrowserView.isTextInputFocused() else { return .ignored }
            toggleExpand()
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !KnowledgeBrowserView.isTextInputFocused() else { return .ignored }
            moveFocus(-1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !KnowledgeBrowserView.isTextInputFocused() else { return .ignored }
            moveFocus(1)
            return .handled
        }
    }
}

// MARK: - 任务详情页顶部的「任务总结与知识沉淀」卡片

struct TaskSummaryCard: View {
    @Environment(AppModel.self) private var appModel
    let view: TaskView
    @State private var editing: KnowledgeEntry?

    var body: some View {
        let sa = appModel.superagent
        if let e = view.knowledge {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.brand)
                    Text("任务总结与知识沉淀")
                        .font(.system(size: 12, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(Theme.textSecondary)

                    if e.needsRefine {
                        Text("· AI 正在提炼…").font(.caption).foregroundStyle(Theme.textTertiary)
                    } else if e.pinned {
                        Text("· 已置顶常驻").font(.caption).foregroundStyle(Theme.brand)
                    }

                    Spacer(minLength: 8)

                    Button(e.pinned ? "取消置顶" : "置顶常驻") {
                        sa.setKnowledgePinned(e.id, pinned: !e.pinned)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("置顶后，同项目下的后续新工单会自动附带这条经验摘要")

                    Button("重新提炼") { sa.summarizeTask(view.id, force: true) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(e.needsRefine)

                    Button("编辑…") { editing = e }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                    Button("接着做…") {
                        appModel.startDerivedTask(scope: view.task.scope, ref: .task(view.id), refTitle: view.task.title)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("新建后续任务，自动继承目录并关联本次任务的总结经验")
                }

                if !e.tldr.isEmpty {
                    PaperMarkdownView(text: e.tldr, style: .body)
                }

                KnowledgeBodySections(entry: e, derivedTasks: view.derivedTasks)
            }
            .saCard()
            .sheet(item: $editing) { entry in
                KnowledgeEditSheet(existing: entry).environment(appModel)
            }
        } else if !view.task.isOpen {
            // 历史旧完成任务尚未总结，或已取消/已放弃的任务想手动沉淀教训
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "book.closed")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textTertiary)
                Text(view.task.status == .done
                     ? "这张历史已完成任务还没有生成知识卡片。"
                     : "任务已结束，若有值得复用的排查结论或踩坑经验可沉淀到知识库。")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 8)
                Button("生成总结入库") {
                    sa.summarizeTask(view.id, force: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if view.task.status == .done {
                    Button("接着做…") {
                        appModel.startDerivedTask(scope: view.task.scope, ref: .task(view.id), refTitle: view.task.title)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md).stroke(Theme.border, lineWidth: 1))
        }
    }
}

private struct KnowledgeBodySections: View {
    @Environment(AppModel.self) private var appModel
    let entry: KnowledgeEntry
    let derivedTasks: [DerivedTaskSummary]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !entry.outcomes.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("交付要点").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                    ForEach(entry.outcomes, id: \.self) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                                .foregroundStyle(Theme.textTertiary)
                                .padding(.top, 1)
                            PaperMarkdownView(text: item, style: .compact)
                        }
                    }
                }
            }

            if !entry.pitfalls.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("踩坑与关键决策（下次关联时自动提示 Agent）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.Status.attention)
                    ForEach(entry.pitfalls, id: \.self) { pit in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.Status.attention)
                                .padding(.top, 3)
                            PaperMarkdownView(text: pit, style: .compact)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.Status.attention.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.Radius.md))
            }

            if !entry.files.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("涉及文件").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                    FlowLayout(spacing: 6) {
                        ForEach(entry.files, id: \.self) { file in
                            Text(file)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 4))
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            if !derivedTasks.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("后续关联任务").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                    FlowLayout(spacing: 6) {
                        ForEach(derivedTasks) { dt in
                            Button {
                                appModel.openWorklist(task: dt.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.turn.down.right").font(.system(size: 10))
                                    Text("\(dt.label) \(dt.title)")
                                        .lineLimit(1)
                                }
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.textPrimary)
                                .padding(.horizontal, 8)
                                .frame(height: 22)
                                .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 新建 / 编辑知识经验弹窗

struct KnowledgeEditSheet: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    let existing: KnowledgeEntry?
    var initialScope: String = ""

    @State private var title = ""
    @State private var scope = ""
    @State private var tldr = ""
    @State private var outcomesText = ""
    @State private var pitfallsText = ""
    @State private var filesText = ""
    @State private var tagsText = ""
    @State private var pinned = false
    @State private var error: String?

    var body: some View {
        let sa = appModel.superagent
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            Text(existing == nil ? "记一条项目经验" : "编辑知识总结 · \(existing!.displayLabel)")
                .font(Theme.Font.headerTitle)

            Field(title: "标题") {
                TextField("简短说明主题，如：agy 空闲心跳与断网续跑处理", text: $title)
                    .textFieldStyle(.roundedBorder)
            }

            Field(title: "一句话结论") {
                TextEditor(text: $tldr).editorBox().frame(height: 54)
            }

            HStack(alignment: .top, spacing: Theme.Space.lg) {
                Field(title: "交付要点 / 解决方案（每行一条）") {
                    TextEditor(text: $outcomesText).editorBox().frame(height: 92)
                }
                Field(title: "踩坑与关键决策（每行一条，优先提示给 Agent）") {
                    TextEditor(text: $pitfallsText).editorBox().frame(height: 92)
                }
            }

            HStack(alignment: .top, spacing: Theme.Space.lg) {
                Field(title: "关键文件路径（每行一个，可选）") {
                    TextEditor(text: $filesText).editorBox().frame(height: 64)
                }
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Field(title: "标签（逗号分隔）") {
                        TextField("如：agy, tmux, 重试", text: $tagsText)
                            .textFieldStyle(.roundedBorder)
                    }
                    Field(title: "所属项目目录") {
                        HStack(spacing: Theme.Space.sm) {
                            Text(scope.isEmpty ? "通用经验" : tilde(scope))
                                .font(.caption.monospaced())
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                            if !scope.isEmpty {
                                Button("清除") { scope = "" }.controlSize(.small)
                            }
                            Button("选择…") {
                                if let p = pickFolder(from: scope, message: "这条经验归属的项目目录") { scope = p }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            Toggle("置顶为该项目常驻经验（同项目新建工单时自动附带摘要）", isOn: $pinned)
                .toggleStyle(.checkbox)
                .font(.callout)

            SheetButtons(
                error: error,
                confirm: "保存",
                enabled: !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                disabledReason: "请先填写经验标题",
                shortcut: KeyboardShortcut(.return, modifiers: .command)
            ) {
                let draft = KnowledgeDraft(
                    scope: scope,
                    title: title,
                    tldr: tldr,
                    outcomes: NewTaskSheet.parseItems(outcomesText),
                    pitfalls: NewTaskSheet.parseItems(pitfallsText),
                    files: NewTaskSheet.parseItems(filesText),
                    tags: tagsText.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace }).map(String.init),
                    pinned: pinned
                )
                sa.actionError = nil
                let saved = sa.saveKnowledge(id: existing?.id, draft: draft)
                if let err = sa.actionError {
                    error = err
                } else if saved != nil {
                    dismiss()
                }
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 620)
        .onAppear {
            if let e = existing {
                title = e.title
                scope = e.scope
                tldr = e.tldr
                outcomesText = e.outcomes.joined(separator: "\n")
                pitfallsText = e.pitfalls.joined(separator: "\n")
                filesText = e.files.joined(separator: "\n")
                tagsText = e.tags.joined(separator: ", ")
                pinned = e.pinned
            } else {
                scope = initialScope
            }
        }
    }
}

// MARK: - 任务详情 / 新建任务共用的「关联历史经验」选择器

struct KnowledgeLinkPicker: View {
    @Environment(AppModel.self) private var appModel
    let currentTaskID: Int64?
    let preferredScope: String
    @Binding var selectedIDs: Set<Int64>
    var onOpenTask: ((Int64) -> Void)?

    @State private var query = ""

    var body: some View {
        let sa = appModel.superagent
        let candidates = Self.candidates(sa: sa, query: query, preferredScope: preferredScope, excludingTask: currentTaskID)

        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Text("关联历史任务总结 / 经验卡")
                    .font(Theme.Font.sectionHeader)
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                if !selectedIDs.isEmpty {
                    Button("清空") { selectedIDs.removeAll() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            TextField("搜索标题、标签、文件名或编号（如 A-14）", text: $query)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            if candidates.isEmpty {
                Text(sa.knowledge.isEmpty ? "知识库暂无已沉淀的任务总结。" : "没有匹配的历史经验。")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(candidates) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Toggle("", isOn: Binding(
                                    get: { selectedIDs.contains(entry.id) },
                                    set: { on in
                                        if on { selectedIDs.insert(entry.id) } else { selectedIDs.remove(entry.id) }
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                                .padding(.top, 2)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(entry.displayLabel)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(Theme.textTertiary)
                                        Text(entry.title)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(Theme.textPrimary)
                                            .lineLimit(1)
                                        if entry.pinned {
                                            Image(systemName: "pin.fill")
                                                .font(.system(size: 9))
                                                .foregroundStyle(Theme.brand)
                                        }
                                    }
                                    if !entry.tldr.isEmpty {
                                        Text(entry.tldr)
                                            .font(.caption)
                                            .foregroundStyle(Theme.textSecondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 4)
                                if let tid = entry.taskID, let onOpenTask {
                                    Button("查看") { onOpenTask(tid) }
                                        .buttonStyle(.borderless)
                                        .font(.caption)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(Theme.Space.md)
        .frame(width: 400)
    }

    private static func candidates(sa: SuperagentRuntime, query: String, preferredScope: String, excludingTask: Int64?) -> [KnowledgeEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty, let engine = sa.engine,
           let hits = try? engine.store.searchKnowledge(query: q, preferredScope: preferredScope, limit: 30) {
            return hits.filter { $0.taskID != excludingTask }
        }
        return sa.knowledge.map(\.entry)
            .filter { $0.taskID != excludingTask }
            .sorted { a, b in
                let aSame = !preferredScope.isEmpty && a.scope == preferredScope
                let bSame = !preferredScope.isEmpty && b.scope == preferredScope
                if aSame != bSame { return aSame && !bSame }
                if a.pinned != b.pinned { return a.pinned && !b.pinned }
                return a.updatedAt > b.updatedAt
            }
    }
}

// MARK: - 清单项内嵌展开摘要抽屉 + 编辑弹窗 + 工单持久化归档弹窗

struct ItemSummaryDrawer: View {
    @Environment(AppModel.self) private var appModel
    let view: TaskView
    let item: Item
    let summary: String
    let editSummary: () -> Void

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var body: some View {
        let ticketView = item.ticketID.flatMap { view.ticket($0) }
        let reviews = item.ticketID.map { tid in
            view.tickets.filter { $0.ticket.reviewOf == tid && !$0.ticket.reportSummary.isEmpty }
        } ?? []
        let sessionName = ticketView?.ticket.session ?? ""
        let liveSession = appModel.hasLiveLocalTmuxSession(sessionName)
        let isStanding = ticketView.map { appModel.superagent.role(for: $0.ticket).standing } ?? false

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
                if let doneBy = item.doneBy, !doneBy.isEmpty {
                    Text("由「\(doneBy)」完成")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                } else {
                    Text("执行记录")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                }
                if let doneAt = item.doneAt {
                    Text("· \(Self.dateFmt.string(from: Date(timeIntervalSince1970: doneAt)))")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                }
                if let tv = ticketView, !tv.ticket.isOpen, !liveSession {
                    Text("· 终端已关闭，摘要已归档")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                }

                Spacer(minLength: 8)

                if let tv = ticketView {
                    if !tv.ticket.branch.isEmpty {
                        Button("看改动") {
                            appModel.showTaskDiff(task: view.id, ticket: tv.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    if let rp = tv.ticket.reportPath, !rp.isEmpty, FileManager.default.fileExists(atPath: rp) {
                        Button("打开报告") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: rp))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    Button("工单 #\(tv.id) 归档…") {
                        appModel.inspectingTicket = .init(ticketID: tv.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    if liveSession && (tv.ticket.isOpen || !isStanding) {
                        Button("打开终端") {
                            appModel.goToTicket(tv.id, forceTerminal: true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                if item.status == .done, view.task.status != .cancelled {
                    Button("打回此项…") {
                        appModel.taskFeedback = TaskFeedbackRequest(taskID: view.id, preselectedOrds: [item.ord])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("仅打回第 \(item.ord) 项对应的工单重做，其余已完成清单项保持不变")
                }

                Button("编辑摘要…", action: editSummary)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }

            if let ack = ticketView?.ticket.ack, !ack.isEmpty {
                Text("目标确认：\(ack)")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .textSelection(.enabled)
            }

            if !summary.isEmpty {
                PaperMarkdownView(text: summary, style: .compact)
            } else {
                Text(item.assignee == .you
                     ? "这项由你手动勾选完成，还没有填写备注；可点右上角「编辑摘要…」记录处理结果。"
                     : "这项暂无保存的文字摘要；可点「工单归档…」查看消息与时间线，或手动补记摘要。")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
            }

            if let lastReview = reviews.last {
                Hairline()
                VStack(alignment: .leading, spacing: 4) {
                    Text("评审工单 #\(lastReview.id) 核对结论")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)
                    PaperMarkdownView(
                        text: lastReview.ticket.reportSummary,
                        style: .compact,
                        foregroundOverride: Theme.textSecondary
                    )
                }
            }
        }
        .padding(12)
        .padding(.leading, 26)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface2.opacity(0.55), in: RoundedRectangle(cornerRadius: Theme.Radius.md))
    }
}

struct ItemSummarySheet: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    let taskID: Int64
    let item: Item

    @State private var text = ""

    var body: some View {
        let sa = appModel.superagent
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            Text("第 \(item.ord) 项摘要 · A-\(taskID)")
                .font(Theme.Font.headerTitle)
            Text(item.text)
                .font(.callout)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(2)
            TextEditor(text: $text)
                .editorBox()
                .frame(minHeight: 160)
            Text("支持 Markdown 格式（列表、`代码`、表格）")
                .font(.caption)
                .foregroundStyle(Theme.textTertiary)
            SheetButtons(
                error: nil,
                confirm: "保存摘要",
                enabled: true,
                shortcut: KeyboardShortcut(.return, modifiers: .command)
            ) {
                sa.editItemSummary(taskID, ord: item.ord, summary: text)
                dismiss()
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 520)
        .onAppear {
            if !item.summary.isEmpty {
                text = item.summary
            } else if let tv = sa.task(taskID) {
                text = TaskCard.effectiveItemSummary(item: item, in: tv)
            }
        }
    }
}

struct TicketArchiveSnapshot: Equatable {
    struct Stamp: Equatable, Hashable {
        let runtimeID: ObjectIdentifier
        let engineID: ObjectIdentifier?
        let ticketID: Int64
        let updatedAt: Double?
        let pendingInputs: Int?
    }

    let stamp: Stamp
    let fallbackTicketView: TicketView?
    let inputs: [TicketInput]
    let events: [TimelineEvent]
    let archive: String?
    let hasReportFile: Bool
}

@MainActor
enum TicketArchiveCache {
    static let maxEntries = 32
    private static var entries: [TicketArchiveSnapshot.Stamp: TicketArchiveSnapshot] = [:]
    private static var order: [TicketArchiveSnapshot.Stamp] = []
    private(set) static var hitCount: Int = 0
    private(set) static var missCount: Int = 0

    static func clearCache() {
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        hitCount = 0
        missCount = 0
    }

    static func stamp(
        for ticketID: Int64,
        inMemoryTicketView: TicketView?,
        runtime sa: SuperagentRuntime
    ) -> TicketArchiveSnapshot.Stamp {
        TicketArchiveSnapshot.Stamp(
            runtimeID: ObjectIdentifier(sa),
            engineID: sa.engine.map(ObjectIdentifier.init),
            ticketID: ticketID,
            updatedAt: inMemoryTicketView?.ticket.updatedAt,
            pendingInputs: inMemoryTicketView?.pendingInputs
        )
    }

    static func resolve(
        for ticketID: Int64,
        inMemoryTicketView: TicketView? = nil,
        runtime sa: SuperagentRuntime
    ) -> TicketArchiveSnapshot {
        let resolvedInMemory = inMemoryTicketView ?? sa.views.first(where: { $0.id == ticketID })
        let key = stamp(for: ticketID, inMemoryTicketView: resolvedInMemory, runtime: sa)

        if let cached = entries[key] {
            hitCount &+= 1
            if order.last != key, let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
                order.append(key)
            }
            return cached
        }

        missCount &+= 1
        let fallbackView = resolvedInMemory == nil ? (try? sa.engine?.view(ticketID)) : nil
        let effectiveView = resolvedInMemory ?? fallbackView
        let inputs = sa.inputs(ticketID)
        let events = sa.events(ticketID)
        let archive = (try? sa.engine?.store.ticketArchive(ticketID)) ?? nil
        let hasReportFile: Bool = {
            guard let rp = effectiveView?.ticket.reportPath, !rp.isEmpty else { return false }
            if LocalPathProbeCache.isNetworkMountPath(rp) { return false }
            return FileManager.default.fileExists(atPath: rp)
        }()

        let snapshot = TicketArchiveSnapshot(
            stamp: key,
            fallbackTicketView: fallbackView,
            inputs: inputs,
            events: events,
            archive: archive,
            hasReportFile: hasReportFile
        )

        if entries[key] == nil, order.count >= maxEntries, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        entries[key] = snapshot
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
        return snapshot
    }
}

struct TicketArchiveSheet: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let ticketID: Int64

    @State private var showLiveActivity: Bool
    @State private var showTerminalSnapshot: Bool
    @State private var cachedSnapshot: TicketArchiveSnapshot?

    init(
        ticketID: Int64,
        initialShowLiveActivity: Bool = true,
        initialShowTerminalSnapshot: Bool = false
    ) {
        self.ticketID = ticketID
        self._showLiveActivity = State(initialValue: initialShowLiveActivity)
        self._showTerminalSnapshot = State(initialValue: initialShowTerminalSnapshot)
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        let sa = appModel.superagent
        let inMemoryTicketView = sa.views.first(where: { $0.id == ticketID })
        let currentStamp = TicketArchiveCache.stamp(
            for: ticketID,
            inMemoryTicketView: inMemoryTicketView,
            runtime: sa
        )
        let snapshot: TicketArchiveSnapshot = {
            if let cachedSnapshot, cachedSnapshot.stamp == currentStamp {
                return cachedSnapshot
            }
            return TicketArchiveCache.resolve(
                for: ticketID,
                inMemoryTicketView: inMemoryTicketView,
                runtime: sa
            )
        }()
        let ticketView = inMemoryTicketView ?? snapshot.fallbackTicketView
        let inputs = snapshot.inputs
        let events = snapshot.events
        let archive = snapshot.archive

        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            if let tv = ticketView {
                let t = tv.ticket
                let liveSession = !t.session.isEmpty && appModel.hasLiveLocalTmuxSession(t.session)
                let hasReportFile = snapshot.hasReportFile

                headerSection(tv: tv, liveSession: liveSession)

                if hasReportFile || t.isOpen || liveSession {
                    quickActionsBar(tv: tv, sa: sa, liveSession: liveSession, hasReportFile: hasReportFile)
                }

                Hairline()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if liveSession && t.isOpen {
                            liveActivityCard(tv: tv)
                        }

                        if tv.stage == .person(.answer), let question = t.attention, !question.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("等你回答的问题", systemImage: "questionmark.bubble")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Theme.Status.attention)
                                Text(question)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.textPrimary)
                                    .textSelection(.enabled)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Theme.Status.attention.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: Theme.Radius.sm)
                                            .stroke(Theme.Status.attention.opacity(0.28), lineWidth: 1)
                                    )
                            }
                        }

                        if !t.ack.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("开工确认").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                                Text(t.ack)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.textPrimary)
                                    .textSelection(.enabled)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("保存的执行摘要 / 最终回报").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                            Group {
                                if t.reportSummary.isEmpty {
                                    Text(t.isOpen ? "（工单仍在运行中，暂未提交阶段或最终文字回报）" : "（该工单未留下文字回报摘要）")
                                        .font(.system(size: 13))
                                        .foregroundStyle(Theme.textTertiary)
                                } else {
                                    PaperMarkdownView(text: t.reportSummary, style: .compact)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md).stroke(Theme.border, lineWidth: 1))
                        }

                        if !inputs.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("往来消息（\(inputs.count) 条）").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                                ForEach(inputs, id: \.id) { msg in
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("\(msg.kind == .human ? "你" : "TFA 系统") · \(Self.timeFmt.string(from: Date(timeIntervalSince1970: msg.createdAt)))")
                                            .font(.caption2)
                                            .foregroundStyle(Theme.textTertiary)
                                        Text(msg.text)
                                            .font(.system(size: 12))
                                            .foregroundStyle(Theme.textSecondary)
                                            .textSelection(.enabled)
                                    }
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Theme.surface2.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                        }

                        if let archive, !archive.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Button {
                                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                                        showTerminalSnapshot.toggle()
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 9, weight: .semibold))
                                            .rotationEffect(.degrees(showTerminalSnapshot ? 90 : 0))
                                        Text("归档终端输出快照")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .foregroundStyle(Theme.textSecondary)
                                }
                                .buttonStyle(.plain)

                                if showTerminalSnapshot {
                                    Text(archive)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(Theme.textSecondary)
                                        .padding(10)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 6))
                                        .textSelection(.enabled)
                                }
                            }
                        }

                        if !events.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("执行时间线（\(events.count) 条）").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                                ForEach(events.prefix(25), id: \.id) { ev in
                                    Text("\(Self.timeFmt.string(from: Date(timeIntervalSince1970: ev.at)))  [\(ev.kind)]  \(ev.text)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(Theme.textTertiary)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 440)
            } else {
                Text("找不到工单 #\(ticketID) 的记录。")
                    .foregroundStyle(Theme.textTertiary)
            }

            HStack {
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 660)
        .onAppear {
            refreshSnapshotIfNeeded(stamp: currentStamp, inMemoryTicketView: inMemoryTicketView, runtime: sa)
        }
        .onChange(of: currentStamp) { _, newStamp in
            refreshSnapshotIfNeeded(
                stamp: newStamp,
                inMemoryTicketView: sa.views.first(where: { $0.id == ticketID }),
                runtime: sa
            )
        }
        .task(id: ticketID) {
            refreshSnapshotIfNeeded(
                stamp: currentStamp,
                inMemoryTicketView: sa.views.first(where: { $0.id == ticketID }),
                runtime: sa
            )
            _ = await appModel.refreshLiveLocalSessions()
        }
    }

    private func refreshSnapshotIfNeeded(
        stamp: TicketArchiveSnapshot.Stamp,
        inMemoryTicketView: TicketView?,
        runtime sa: SuperagentRuntime
    ) {
        guard cachedSnapshot?.stamp != stamp else { return }
        cachedSnapshot = TicketArchiveCache.resolve(
            for: ticketID,
            inMemoryTicketView: inMemoryTicketView,
            runtime: sa
        )
    }

    // MARK: - 顶部标题与状态徽标

    private func headerSection(tv: TicketView, liveSession: Bool) -> some View {
        let t = tv.ticket
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text("工单 #\(t.id)")
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 5))

                HStack(spacing: 4) {
                    Image(systemName: tv.stage.symbol)
                        .font(.system(size: 10, weight: .semibold))
                    Text(t.isOpen ? "实况 · \(tv.stage.label)" : tv.stage.label)
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(tv.stage.tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(tv.stage.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))

                if !t.isOpen {
                    Text(liveSession ? "会话保留 · 已结单" : "已归档")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                }

                Spacer(minLength: 0)
            }

            Text(t.title)
                .font(Theme.Font.headerTitle)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)

            HStack(spacing: 8) {
                AssigneeChip(assignee: .agent(role: t.role))

                if !t.branch.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 9.5))
                        Text(t.branch)
                            .font(.system(size: 11, design: .monospaced))
                    }
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                    .help(t.dir)
                }

                if let taskID = t.taskID {
                    TaskChip(label: "A-\(taskID)") {
                        dismiss()
                        appModel.openWorklist(task: taskID)
                    }
                }

                Spacer(minLength: 4)

                if !liveSession {
                    Text("终端会话已关闭 · 记录已归档")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    // MARK: - 快捷动作栏（报告 / 补充与重试 / 低调二级终端调试入口）

    private func quickActionsBar(tv: TicketView, sa: SuperagentRuntime, liveSession: Bool, hasReportFile: Bool) -> some View {
        let t = tv.ticket
        let waitingAnswer = tv.stage == .person(.answer)

        return HStack(alignment: .center, spacing: Theme.Space.sm) {
            if hasReportFile, let rp = t.reportPath {
                if waitingAnswer {
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: rp))
                    } label: {
                        Label("打开完整报告", systemImage: "doc.richtext")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(rp)
                } else {
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: rp))
                    } label: {
                        Label("打开完整报告", systemImage: "doc.richtext")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help(rp)
                }
            }

            if t.isOpen {
                if waitingAnswer {
                    Button {
                        let id = t.id
                        dismiss()
                        appModel.ticketFeedback = TicketFeedbackRequest(ticketID: id, kind: .answer)
                    } label: {
                        Label("回答问题…", systemImage: "text.bubble")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button {
                        let id = t.id
                        dismiss()
                        appModel.ticketFeedback = TicketFeedbackRequest(ticketID: id, kind: .add)
                    } label: {
                        Label("发补充说明…", systemImage: "plus.bubble")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    sa.retry(t.id)
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("重新驱动工单 #\(t.id) 执行")
            }

            Spacer(minLength: 8)

            if liveSession {
                Button {
                    let s = t.session
                    dismiss()
                    appModel.peekTerminal(sessionName: s)
                } label: {
                    Label("原位看终端", systemImage: "rectangle.bottomhalf.inset.filled")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("在当前页面底部拉开原位终端窥视窗（\(t.session)）")

                Button {
                    let s = t.session
                    dismiss()
                    appModel.activateSessionFullScreen(s)
                } label: {
                    Label("全屏终端", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("切换到全屏终端视图（\(t.session)）")
            }
        }
    }

    // MARK: - 实时终端最新动态预览小卡片

    private func liveActivityCard(tv: TicketView) -> some View {
        let t = tv.ticket
        let isWorking = appModel.activity.isWorking(name: t.session)
        let latestLine = appModel.activity.line(t.session)?.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                        showLiveActivity.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                            .rotationEffect(.degrees(showLiveActivity ? 90 : 0))
                        Circle()
                            .fill(isWorking ? Theme.Status.positive : Theme.Colors.pewter)
                            .frame(width: 6.5, height: 6.5)
                        Text("实时终端最新动态")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                        Text("· \(t.session)")
                            .font(.caption.monospaced())
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                Text(isWorking ? "正在输出" : "会话在线")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isWorking ? Theme.Status.positive : Theme.textTertiary)
            }

            if showLiveActivity {
                if let latestLine, !latestLine.isEmpty {
                    Text(latestLine)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
                        .textSelection(.enabled)
                } else {
                    Text(liveFallbackHint(stage: tv.stage, ticket: t))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Theme.chrome.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md).stroke(Theme.border, lineWidth: 1))
    }

    private func liveFallbackHint(stage: Stage, ticket: Ticket) -> String {
        switch stage {
        case .working(let queued):
            if queued {
                return "正在排队等待空闲执行槽位…"
            }
            return ticket.ack.isEmpty
                ? "执行终端在线处理中，当前暂无新的滚动输出行。"
                : "正在按开工确认推进中，当前暂无新的滚动输出行。"
        case .person(.answer):
            return "执行终端已暂停，正在等待你回答问题。"
        case .person(.review):
            return "工单已提交结果，正在等待评审确认。"
        case .person(.blocked):
            return "工单当前受阻，可发补充说明或重试。"
        case .person(.failed):
            return "本轮执行遇到错误，可查看摘要或点「重试」继续。"
        case .person(.delivery):
            return ticket.deliveryError ?? "消息送达受阻，可点「重试」重新投递。"
        case .person(.stalled):
            return "执行终端暂时停下且未提交回报，可点「原位看终端」检查或直接重试。"
        case .idle:
            return "执行终端在线待命中。"
        case .ended:
            return "工单已结单。"
        }
    }
}
