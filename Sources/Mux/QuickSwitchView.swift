import Foundation
import SwiftUI
import SuperagentCore
import TmuxKit

/// 全局快速跳转动作项（无输入时置顶核心常用项，有输入时全部参与模糊匹配）。
enum QuickSwitchAction: String, CaseIterable, Identifiable {
    case newTask
    case speakToSupervisor
    case viewInbox
    case openKnowledgeBase
    case openSettings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newTask: return "新建任务"
        case .speakToSupervisor: return "一句话找主管拆单"
        case .viewInbox: return "查看需要你的任务"
        case .openKnowledgeBase: return "打开项目知识库"
        case .openSettings: return "打开清单设置"
        }
    }

    var symbol: String {
        switch self {
        case .newTask: return "plus.circle.fill"
        case .speakToSupervisor: return "sparkles"
        case .viewInbox: return "tray.full"
        case .openKnowledgeBase: return "books.vertical"
        case .openSettings: return "gearshape"
        }
    }

    var shortcutHint: String? {
        switch self {
        case .newTask: return "⌘T"
        case .speakToSupervisor: return "⌘L"
        case .viewInbox: return "⌘1"
        case .openKnowledgeBase: return "⌘4"
        case .openSettings: return nil
        }
    }

    var searchKeywords: String {
        switch self {
        case .newTask: return "创建任务 加任务 新任务 new task"
        case .speakToSupervisor: return "向主管发话 对主管说 主管对话 拆单"
        case .viewInbox: return "需要你 收件箱 待处理 inbox"
        case .openKnowledgeBase: return "知识库 经验卡 历史总结 kb knowledge"
        case .openSettings: return "设置 工作流 角色 规则 组织 定时 settings"
        }
    }

    /// 无输入时默认置顶展示的最常用 4 项。
    var shownWhenEmpty: Bool {
        switch self {
        case .newTask, .speakToSupervisor, .viewInbox, .openKnowledgeBase:
            return true
        case .openSettings:
            return false
        }
    }
}

/// 统一的全局快速跳转结果项：快捷指令 · 任务 · 知识库经验卡 · 后台终端。
enum QuickSwitchItem: Identifiable {
    case action(QuickSwitchAction)
    case task(TaskView)
    case knowledge(KnowledgeView)
    case terminal(ConnectionSession)

    enum SectionKind: Hashable {
        case actions
        case tasks
        case knowledge
        case terminals

        var title: String {
            switch self {
            case .actions: return "快捷指令"
            case .tasks: return "任务"
            case .knowledge: return "知识库"
            case .terminals: return "后台终端"
            }
        }
    }

    var id: String {
        switch self {
        case .action(let action): return "action:\(action.id)"
        case .task(let tv): return "task:\(tv.id)"
        case .knowledge(let kv): return "knowledge:\(kv.id)"
        case .terminal(let conn): return "terminal:\(conn.id.uuidString)"
        }
    }

    var section: SectionKind {
        switch self {
        case .action: return .actions
        case .task: return .tasks
        case .knowledge: return .knowledge
        case .terminal: return .terminals
        }
    }
}

/// 全局工作台命令与跳转面板（⌘K）：支持在任务（A-<id>）、知识库（K-<id>）、快捷动作与后台终端间键盘直达。
struct QuickSwitchView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var query = ""
    @State private var highlighted = 0
    @State private var didExecute = false
    /// Last reported hover location. Used to distinguish a real mouse *move* from the list merely
    /// scrolling under a stationary cursor — only an actual move should steal keyboard highlight.
    @State private var lastHover: CGPoint?
    @FocusState private var fieldFocused: Bool

    private var results: [QuickSwitchItem] {
        Self.buildItems(
            query: query,
            tasks: appModel.superagent.tasks,
            knowledge: appModel.superagent.knowledge,
            connections: appModel.connections
        )
    }

    var body: some View {
        let items = results
        let needCount = appModel.superagent.tasksNeedingYou.count
        VStack(spacing: 0) {
            // 顶部搜索输入栏
            HStack(spacing: Theme.Space.md) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                TextField("搜索任务（如 A-28）、知识卡或快捷操作…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.textPrimary)
                    .focused($fieldFocused)
                    .onSubmit { choose(highlighted, modifiers: []) }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .help("清空输入")
                    .accessibilityLabel("清空搜索词")
                }
                KeyHintChip(label: "Esc")
            }
            .padding(.horizontal, Theme.Space.xl)
            .padding(.vertical, 14)
            .background(Theme.surface)

            Rectangle()
                .fill(Theme.border)
                .frame(height: 1)

            // 搜索结果列表
            if items.isEmpty {
                VStack(spacing: Theme.Space.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 22))
                        .foregroundStyle(Theme.textTertiary)
                    Text("没有匹配的任务、知识卡或快捷操作")
                        .font(Theme.Font.emptyBody)
                        .foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.surface)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Theme.Space.xxs) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                if idx == 0 || items[idx - 1].section != item.section {
                                    Text(item.section.title)
                                        .font(Theme.Font.sectionHeader)
                                        .foregroundStyle(Theme.textTertiary)
                                        .padding(.horizontal, Theme.Space.md)
                                        .padding(.top, idx == 0 ? Theme.Space.xs : Theme.Space.md)
                                        .padding(.bottom, Theme.Space.xxs)
                                        .accessibilityAddTraits(.isHeader)
                                }

                                QuickSwitchRow(
                                    item: item,
                                    isHighlighted: idx == highlighted,
                                    inboxNeedCount: needCount,
                                    canPeekLocalTerminal: appModel.worklistSelected
                                )
                                .id(idx)
                                .contentShape(Rectangle())
                                .onTapGesture { choose(idx, modifiers: []) }
                                // Only a genuine cursor move should grab highlight. When ↑/↓
                                // scroll a row under a stationary mouse the location is
                                // unchanged, so we leave the keyboard highlight intact.
                                .onContinuousHover(coordinateSpace: .local) { phase in
                                    switch phase {
                                    case .active(let location):
                                        if location != lastHover {
                                            lastHover = location
                                            highlighted = idx
                                        }
                                    case .ended:
                                        break
                                    }
                                }
                            }
                        }
                        .padding(Theme.Space.sm)
                    }
                    .background(Theme.surface)
                    .onChange(of: highlighted) { _, h in
                        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                            proxy.scrollTo(h, anchor: .center)
                        }
                    }
                }
            }

            Rectangle()
                .fill(Theme.border)
                .frame(height: 1)

            // 底部纸面提示栏
            let activeItem = items.indices.contains(highlighted) ? items[highlighted] : nil
            let secondary = activeItem.map {
                Self.secondaryActionHint(for: $0, worklistSelected: appModel.worklistSelected)
            }
            HStack(spacing: Theme.Space.md) {
                Text("↑↓ 选择")
                Text("·").foregroundStyle(Theme.textTertiary)
                Text(enterActionHint(for: activeItem))
                if let powerHint = secondary?.cmdReturn ?? secondary?.optReturn {
                    Text("·").foregroundStyle(Theme.textTertiary)
                    Text(powerHint)
                        .foregroundStyle(Theme.textPrimary)
                        .fontWeight(.medium)
                }
                Spacer(minLength: Theme.Space.sm)
                Text("⌘K 全局快速跳转")
            }
            .lineLimit(1)
            .font(.caption)
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, Theme.Space.xl)
            .frame(height: 28)
            .background(Theme.chrome)
        }
        .frame(width: 580, height: 440)
        .background(Theme.surface)
        .background {
            Group {
                Button("") { choose(highlighted, modifiers: .command) }
                    .keyboardShortcut(.return, modifiers: .command)
                Button("") { choose(highlighted, modifiers: .option) }
                    .keyboardShortcut(.return, modifiers: .option)
            }
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        .onAppear {
            didExecute = false
            fieldFocused = true
            highlighted = 0
        }
        .onChange(of: query) { _, _ in
            highlighted = 0
        }
        .onChange(of: items.count) { _, newCount in
            if newCount == 0 {
                highlighted = 0
            } else if highlighted >= newCount {
                highlighted = newCount - 1
            }
        }
        // Single-line TextField doesn't use ↑/↓, so they bubble up here as move commands.
        .onMoveCommand { direction in
            switch direction {
            case .up: jump(to: highlighted - 1)
            case .down: jump(to: highlighted + 1)
            default: break
            }
        }
        .onKeyPress(keys: [.return]) { keyPress in
            if keyPress.modifiers.contains(.command) {
                choose(highlighted, modifiers: .command)
                return .handled
            }
            if keyPress.modifiers.contains(.option) {
                choose(highlighted, modifiers: .option)
                return .handled
            }
            if !fieldFocused {
                choose(highlighted, modifiers: [])
                return .handled
            }
            return .ignored
        }
        // Page/Home/End jumps. We clamp every target so an empty result set is safe.
        .onKeyPress(.pageUp) { jump(to: highlighted - 8); return .handled }
        .onKeyPress(.pageDown) { jump(to: highlighted + 8); return .handled }
        .onKeyPress(.home) { jump(to: 0); return .handled }
        .onKeyPress(.end) { jump(to: results.count - 1); return .handled }
        .onExitCommand { dismiss() }
    }

    private func enterActionHint(for item: QuickSwitchItem?) -> String {
        guard let item else { return "↵ 执行" }
        switch item {
        case .action: return "↵ 执行指令"
        case .task(let tv): return "↵ 打开任务 A-\(tv.id)"
        case .knowledge(let kv): return "↵ 打开知识卡 \(kv.entry.kbLabel)"
        case .terminal(let conn):
            if appModel.worklistSelected && conn.host == nil && !conn.isEnded {
                return "↵ 原位窥视终端"
            }
            return "↵ 切换到终端"
        }
    }

    /// Clamp `target` into the valid result range and move the highlight there. No-op when there
    /// are no results, so Home/End/Page/Arrow keys are always safe to press.
    private func jump(to target: Int) {
        let count = results.count
        guard count > 0 else { return }
        highlighted = min(max(0, target), count - 1)
    }

    private func choose(_ index: Int, modifiers: EventModifiers = []) {
        let items = results
        guard !didExecute, items.indices.contains(index) else { return }
        didExecute = true
        Self.executeItem(items[index], modifiers: modifiers, appModel: appModel, dismiss: { dismiss() })
    }

    // MARK: - 修饰键进阶动作（⌘↵ / ⌥↵）

    @MainActor
    static func secondaryActionHint(
        for item: QuickSwitchItem,
        worklistSelected: Bool
    ) -> (cmdReturn: String?, optReturn: String?) {
        switch item {
        case .action:
            return (nil, nil)

        case .task(let tv):
            if tv.task.isOpen, let first = tv.needsYou.first {
                switch first {
                case .answer:
                    return ("⌘↵ 回答", nil)
                case .review:
                    return ("⌘↵ 看改动评审", nil)
                case .blocked:
                    if isHandbackNeed(tv) {
                        return ("⌘↵ 查看退回", nil)
                   }
                    return ("⌘↵ 补充说明", nil)
                case .stalled:
                    return ("⌘↵ 补充说明", nil)
                case .failed, .delivery:
                    return ("⌘↵ 立即重试", nil)
                }
            } else if tv.task.isOpen && tv.unassignedCount > 0 {
                return ("⌘↵ 打开处理", nil)
            } else if !tv.tickets.isEmpty {
                return ("⌘↵ 看工单归档", nil)
            } else {
                return (nil, nil)
            }

        case .knowledge:
            return ("⌘↵ 引用向主管发话", nil)

        case .terminal(let conn):
            guard conn.host == nil, !conn.isEnded else {
                return (nil, nil)
            }
            if worklistSelected {
                return (nil, "⌥↵ 全屏终端")
            } else {
                return (nil, "⌥↵ 原位抽屉")
            }
        }
    }

    @MainActor
    static func executeItem(
        _ item: QuickSwitchItem,
        modifiers: EventModifiers,
        appModel: AppModel,
        dismiss: () -> Void
    ) {
        let hasCommand = modifiers.contains(.command)
        let hasOption = modifiers.contains(.option)

        switch item {
        case .action(let action):
            dismiss()
            switch action {
            case .newTask:
                DispatchQueue.main.async {
                    appModel.requestNewTaskFromAnywhere()
                }
            case .speakToSupervisor:
                DispatchQueue.main.async {
                    appModel.focusSupervisorInput()
                }
            case .viewInbox:
                appModel.selectWorklistFocus(.inbox)
            case .openKnowledgeBase:
                appModel.openKnowledgeBase(entryID: nil)
            case .openSettings:
                appModel.openWorklistSettings(nil)
            }

        case .task(let tv):
            guard hasCommand else {
                appModel.openWorklist(task: tv.id)
                dismiss()
                return
            }
            if tv.task.isOpen, let first = tv.needsYou.first {
                switch first {
                case .answer:
                    appModel.openWorklist(task: tv.id)
                    if let tid = resolvedTicketID(for: .answer, in: tv) {
                        appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tid, kind: .answer)
                    }
                case .review:
                    appModel.openWorklist(task: tv.id)
                    if let tid = resolvedTicketID(for: .review, in: tv) {
                        appModel.worklistDiffTicketID = nil
                        appModel.showTaskDiff(task: tv.id, ticket: tid)
                    }
                case .blocked:
                    appModel.openWorklist(task: tv.id)
                    if !isHandbackNeed(tv), let tid = resolvedTicketID(for: .blocked, in: tv) {
                        appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tid, kind: .add)
                    }
                case .stalled:
                    appModel.openWorklist(task: tv.id)
                    if let tid = resolvedTicketID(for: .stalled, in: tv) {
                        appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tid, kind: .add)
                    }
                case .failed, .delivery:
                    if let tid = resolvedTicketID(for: first, in: tv) {
                        appModel.superagent.retry(tid)
                    } else if tv.canRetry {
                        appModel.superagent.retryTask(tv.id)
                    }
                    appModel.openWorklist(task: tv.id)
                }
            } else if tv.task.isOpen && tv.unassignedCount > 0 {
                appModel.openWorklist(task: tv.id)
            } else {
                appModel.openWorklist(task: tv.id)
                if let latest = tv.tickets.last {
                    appModel.inspectingTicket = .init(ticketID: latest.id)
                }
            }
            dismiss()

        case .knowledge(let kv):
            if hasCommand {
                appModel.openWorklist()
                appModel.worklistTab = .tasks
                dismiss()
                NotificationCenter.default.post(
                    name: Notification.Name("tfa.composer.attachKnowledge"),
                    object: nil,
                    userInfo: [
                        "id": kv.entry.id,
                        "title": kv.entry.title,
                        "scope": kv.entry.scope,
                    ]
                )
                DispatchQueue.main.async {
                    appModel.focusSupervisorInput()
                }
            } else {
                appModel.openKnowledgeBase(entryID: kv.entry.id)
                dismiss()
            }

        case .terminal(let conn):
            let sessionName = conn.controller.connection.sessionName
            let isLiveLocal = conn.host == nil && !conn.isEnded && appModel.hasLiveLocalTmuxSession(sessionName)
            dismiss()
            if hasOption, isLiveLocal {
                if appModel.worklistSelected {
                    appModel.activateSessionFullScreen(sessionName)
                } else {
                    appModel.openWorklist()
                    appModel.peekTerminal(sessionName: sessionName)
                }
            } else if appModel.worklistSelected, isLiveLocal {
                appModel.peekTerminal(sessionName: sessionName)
            } else {
                appModel.reveal(conn.id)
            }
        }
    }

    private static func isHandbackNeed(_ tv: TaskView) -> Bool {
        tv.handbackNeed != nil || (tv.ticket(needing: .blocked) == nil && !tv.handbacks.isEmpty)
    }

    private static func resolvedTicketID(for action: PersonAction, in tv: TaskView) -> Int64? {
        if action == .review {
            return tv.ticket(needing: .review)?.id
                ?? TaskDiff.tickets(tv).last?.id
                ?? tv.tickets.last(where: { $0.ticket.reviewOf == nil })?.id
                ?? tv.tickets.last?.id
                ?? tv.items.compactMap(\.ticketID).last
        }
        return tv.ticket(needing: action)?.id
            ?? tv.tickets.last(where: \.ticket.isOpen)?.id
            ?? tv.tickets.last?.id
            ?? tv.items.compactMap(\.ticketID).last
    }

    // MARK: - 搜索构建与模糊匹配

    @MainActor
    static func buildItems(
        query: String,
        tasks: [TaskView],
        knowledge: [KnowledgeView],
        connections: [ConnectionSession]
    ) -> [QuickSwitchItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1) 快捷指令（无输入展示常用 4 项，有输入时全部参与匹配）
        let actionItems: [QuickSwitchItem]
        if q.isEmpty {
            actionItems = QuickSwitchAction.allCases
                .filter(\.shownWhenEmpty)
                .map(QuickSwitchItem.action)
        } else {
            actionItems = QuickSwitchAction.allCases
                .compactMap { action -> (rank: Int, action: QuickSwitchAction)? in
                    let hay = "\(action.title) \(action.searchKeywords)".lowercased()
                    guard let rank = matchRank(q, exactKeys: [action.title.lowercased()], in: hay) else { return nil }
                    return (rank, action)
                }
                .sorted { $0.rank < $1.rank }
                .map { .action($0.action) }
        }

        // 2) 任务（A-<id>）：需要你的优先，其次进行中，最后已结束；按更新时间倒序
        let orderedTasks = tasks.sorted(by: compareTaskPriority)
        let taskItems: [QuickSwitchItem]
        if q.isEmpty {
            taskItems = orderedTasks.prefix(12).map(QuickSwitchItem.task)
        } else {
            taskItems = orderedTasks
                .enumerated()
                .compactMap { offset, tv -> (rank: Int, offset: Int, tv: TaskView)? in
                    let hay = "a-\(tv.id) a\(tv.id) \(tv.task.title) \(tv.task.scope)".lowercased()
                    let exact = ["a-\(tv.id)", "a\(tv.id)", "\(tv.id)"]
                    guard let rank = matchRank(q, exactKeys: exact, in: hay) else { return nil }
                    return (rank, offset, tv)
                }
                .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
                .map { .task($0.tv) }
        }

        // 3) 知识库经验卡（K-<id>）：匹配标题、摘要与标签
        let activeKnowledge = knowledge.filter { !$0.entry.archived }
        let knowledgeItems: [QuickSwitchItem]
        if q.isEmpty {
            knowledgeItems = activeKnowledge.prefix(6).map(QuickSwitchItem.knowledge)
        } else {
            knowledgeItems = activeKnowledge
                .enumerated()
                .compactMap { offset, kv -> (rank: Int, offset: Int, kv: KnowledgeView)? in
                    let e = kv.entry
                    let tags = e.tags.joined(separator: " ")
                    let hay = "k-\(e.id) k\(e.id) \(e.displayLabel) \(e.title) \(e.tldr) \(tags) \(e.scope)".lowercased()
                    var exact = ["k-\(e.id)", "k\(e.id)"]
                    if let tid = e.taskID {
                        exact.append(contentsOf: ["a-\(tid)", "a\(tid)"])
                    }
                    guard let rank = matchRank(q, exactKeys: exact, in: hay) else { return nil }
                    return (rank, offset, kv)
                }
                .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
                .map { .knowledge($0.kv) }
        }

        // 4) 后台终端（置于最末分组）：匹配会话名与目录
        let orderedConnections = connections.sorted { a, b in
            if a.isEnded != b.isEnded { return !a.isEnded }
            return false
        }
        let terminalItems: [QuickSwitchItem]
        if q.isEmpty {
            terminalItems = orderedConnections.prefix(12).map(QuickSwitchItem.terminal)
        } else {
            terminalItems = orderedConnections
                .enumerated()
                .compactMap { offset, conn -> (rank: Int, offset: Int, conn: ConnectionSession)? in
                    let sessionName = conn.controller.attachedSession?.name ?? conn.controller.connection.sessionName
                    let rawPath = conn.currentPath ?? ""
                    let shortPath = shortenHome(rawPath)
                    let hay = "\(conn.title) \(sessionName) \(rawPath) \(shortPath) \(conn.subtitle)".lowercased()
                    let exact = [conn.title.lowercased(), sessionName.lowercased()]
                    guard let rank = matchRank(q, exactKeys: exact, in: hay) else { return nil }
                    return (rank, offset, conn)
                }
                .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
                .map { .terminal($0.conn) }
        }

        return actionItems + taskItems + knowledgeItems + terminalItems
    }

    private static func compareTaskPriority(_ lhs: TaskView, _ rhs: TaskView) -> Bool {
        func tier(_ tv: TaskView) -> Int {
            if tv.task.isOpen && !tv.needsYou.isEmpty { return 0 }
            if tv.task.isOpen && tv.task.syncState != "claimable" { return 1 }
            if tv.task.isOpen { return 2 }
            return 3
        }
        let lt = tier(lhs), rt = tier(rhs)
        if lt != rt { return lt < rt }
        if lhs.task.updatedAt != rhs.task.updatedAt { return lhs.task.updatedAt > rhs.task.updatedAt }
        return lhs.id > rhs.id
    }

    /// 结合精确编号、前缀、连续子串与子序列模糊匹配的排序分值（越小越靠前；不匹配返回 nil）。
    private static func matchRank(_ needle: String, exactKeys: [String] = [], in haystack: String) -> Int? {
        if exactKeys.contains(needle) { return 0 }
        if exactKeys.contains(where: { $0.hasPrefix(needle) }) || haystack.hasPrefix(needle) { return 1 }
        if haystack.contains(needle) { return 2 }
        if fuzzy(needle, in: haystack) { return 3 }
        return nil
    }

    /// Subsequence ("fuzzy") match: every char of `needle` appears in `haystack`, in order (case-insensitive).
    static func fuzzy(_ needle: String, in haystack: String) -> Bool {
        let n = needle.lowercased()
        let h = haystack.lowercased()
        var i = n.startIndex
        guard i != n.endIndex else { return true }
        for c in h {
            if c == n[i] {
                i = n.index(after: i)
                if i == n.endIndex { return true }
            }
        }
        return false
    }

    fileprivate static func shortenHome(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}

// MARK: - 单行渲染（纸面主题）

private struct QuickSwitchRow: View {
    let item: QuickSwitchItem
    let isHighlighted: Bool
    let inboxNeedCount: Int
    let canPeekLocalTerminal: Bool

    var body: some View {
        rowContent
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.sm)
                    .fill(rowBackground)
            )
            .overlay {
                if isHighlighted {
                    RoundedRectangle(cornerRadius: Theme.Radius.sm)
                        .stroke(Theme.borderStrong.opacity(0.65), lineWidth: 1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityAddTraits(isHighlighted ? [.isSelected] : [])
    }

    private var rowBackground: Color {
        if isHighlighted {
            return Theme.chrome
        }
        if case .task(let tv) = item, tv.task.isOpen && !tv.needsYou.isEmpty {
            return Theme.Status.attention.opacity(0.06)
        }
        return .clear
    }

    @ViewBuilder
    private var rowContent: some View {
        switch item {
        case .action(let action):
            HStack(spacing: Theme.Space.md) {
                Image(systemName: action.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(action == .viewInbox && inboxNeedCount > 0 ? Theme.Status.attention : Theme.brand)
                    .frame(width: 20)
                Text(action.title)
                    .font(Theme.Font.rowTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if action == .viewInbox, inboxNeedCount > 0 {
                    StateTag(text: "\(inboxNeedCount) 件需要你", tint: Theme.Status.attention)
                }
                Spacer(minLength: Theme.Space.sm)
                if let shortcut = action.shortcutHint {
                    KeyHintChip(label: shortcut)
                }
            }

        case .task(let tv):
            let tag = taskStatusCapsule(for: tv)
            HStack(spacing: Theme.Space.md) {
                MonoIDChip(
                    label: "A-\(tv.id)",
                    attention: tv.task.isOpen && !tv.needsYou.isEmpty
                )
                Text(tv.task.title)
                    .font(Theme.Font.rowTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if !tv.task.scope.isEmpty {
                    Text(WorklistSections.projectName(tv.task.scope))
                        .font(Theme.Font.rowSubtitle)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Space.sm)
                StateTag(text: tag.text, tint: tag.tint)
            }

        case .knowledge(let kv):
            let e = kv.entry
            HStack(spacing: Theme.Space.md) {
                Image(systemName: e.pinned ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(e.pinned ? Theme.brand : Theme.textSecondary)
                    .frame(width: 18)
                MonoIDChip(label: e.kbLabel, attention: false)
                Text(e.title)
                    .font(Theme.Font.rowTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Space.sm)
                if let firstTag = e.tags.first {
                    Text("#\(firstTag)")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                } else if !e.scope.isEmpty {
                    Text(e.projectName)
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
            }

        case .terminal(let conn):
            let status = TerminalStatus.of(conn)
            let subtitle = terminalSubtitle(for: conn)
            HStack(spacing: Theme.Space.md) {
                KindBadge(kind: TerminalKind.of(conn), dimmed: conn.isEnded)
                Text(conn.title)
                    .font(Theme.Font.rowTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Theme.Font.rowSubtitle)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: Theme.Space.sm)
                if canPeekLocalTerminal && conn.host == nil && !conn.isEnded {
                    Text("原位窥视")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 4))
                }
                StatusIndicator(status: status, size: 10)
            }
        }
    }

    /// 任务状态胶囊：需要你统一使用琥珀色提醒（失败/送达失败保留语义态或需要你琥珀态）。
    private func taskStatusCapsule(for tv: TaskView) -> (text: String, tint: Color) {
        if tv.task.isOpen, let need = tv.needsYou.first {
            return (need.label, Theme.Status.attention)
        }
        return tv.stateTag
    }

    private func terminalSubtitle(for conn: ConnectionSession) -> String {
        let path = QuickSwitchView.shortenHome(conn.currentPath ?? "")
        if !path.isEmpty {
            return path
        }
        return conn.subtitle
    }

    private var accessibilityText: String {
        switch item {
        case .action(let action):
            return "快捷指令：\(action.title)"
        case .task(let tv):
            let tag = taskStatusCapsule(for: tv)
            return "任务 A-\(tv.id)，\(tv.task.title)，\(tag.text)"
        case .knowledge(let kv):
            return "知识卡 \(kv.entry.kbLabel)，\(kv.entry.title)"
        case .terminal(let conn):
            return "终端 \(conn.title)，\(TerminalStatus.of(conn).label)"
        }
    }
}

private struct MonoIDChip: View {
    let label: String
    let attention: Bool

    var body: some View {
        Text(label)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(attention ? Theme.Status.attention : Theme.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                (attention ? Theme.Status.attention.opacity(0.12) : Theme.surface2),
                in: RoundedRectangle(cornerRadius: 4)
            )
    }
}

private struct KeyHintChip: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(Theme.textTertiary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
    }
}
