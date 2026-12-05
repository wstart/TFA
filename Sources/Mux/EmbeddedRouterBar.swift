import AppKit
import SwiftUI
import SuperagentCore
import UniformTypeIdentifiers

/// 「我的工作」主舞台顶部多模态富输入舱 + 原位「主管速答卡」：
/// 1. 多行自适应编辑器（保留完整 Markdown、缩进与代码块），支持 `⌘V` 粘贴截图/文件与拖拽附件暂存；
/// 2. 上下文胶囊栏支持关联目标项目（`@`）、引用任务与历史经验卡（`#`）及本地附件预览；
/// 3. 对接 `submitInputPipeline` 智能分流：简单问题原位展开 GFM「主管速答卡」，复杂工作拆解进清单并支持「拆完直接派单」。
struct EmbeddedRouterBar: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var onManualNewTask: (() -> Void)? = nil

    @AppStorage("inputPipeAutoAssign") private var autoAssign: Bool = false
    @AppStorage("inputPipeSpeedProfile") private var speedProfileRaw: String = InputSpeedProfile.fastAgy.rawValue

    @State private var prompt: String = ""
    @State private var editorHeight: CGFloat = InputComposerTextView.minHeight
    @State private var inputFocused: Bool = false
    @State private var focusMountRetryTick: Int = 0
    @State private var isDropTargeted: Bool = false

    @State private var scopeSelection: InputComposerScopeSelection = .followFilter
    @State private var referencedTasks: [Int64] = []
    @State private var referencedKnowledge: [KnowledgeRef] = []
    @State private var attachedKnowledgeTitles: [KnowledgeRef: String] = [:]
    @State private var attachments: [InputAttachment] = []
    @State private var routeMode: InputRouteMode = .smart

    @State private var lastSubmittedDraft: SubmittedDraft?
    @State private var cancelledByUser: Bool = false
    @State private var feedback: Feedback?
    @State private var clearFeedbackTask: Task<Void, Never>?
    @State private var copiedReplyID: String?
    @State private var clearCopiedTask: Task<Void, Never>?
    @State private var dismissedReply: DirectSupervisorReply?

    init(onManualNewTask: (() -> Void)? = nil) {
        self.onManualNewTask = onManualNewTask
        InputComposerNotificationBridge.shared.ensureInstalled()
    }

    private struct SubmittedDraft: Equatable {
        let text: String
        let attachments: [InputAttachment]
        let referencedTasks: [Int64]
        let referencedKnowledge: [KnowledgeRef]
        let scopeSelection: InputComposerScopeSelection
    }

    private struct Feedback: Equatable {
        let id = UUID()
        let ok: Bool
        let message: String
        var createdTaskIDs: [Int64] = []
        var autoAssigned: Bool = false
    }

    /// 渐进披露状态判定：空闲时收起为 44pt 极简命令栏，任意激活信号出现时平滑展开完整多行输入舱。
    static func shouldExpandComposer(
        isFocused: Bool,
        draft: String,
        hasAttachments: Bool,
        hasReferences: Bool,
        isDropTargeted: Bool,
        sending: Bool,
        hasFeedback: Bool,
        hasActiveReply: Bool,
        routeMode: InputRouteMode
    ) -> Bool {
        isFocused
            || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || hasAttachments
            || hasReferences
            || isDropTargeted
            || sending
            || hasFeedback
            || hasActiveReply
            || routeMode != .smart
    }

    @MainActor
    static func undoAutoAssignedTasks(ids: [Int64], sa: SuperagentRuntime, appModel: AppModel) {
        for id in ids {
            if let tv = sa.task(id) {
                let reset = tv.items
                    .filter { $0.status != .done }
                    .map { SuperagentEngine.Allocation(ord: $0.ord, to: .unassigned) }
                if !reset.isEmpty {
                    sa.assign(id, reset)
                }
            }
        }
        if let firstID = ids.first {
            appModel.openWorklist(task: firstID)
        }
    }

    private var speedProfile: InputSpeedProfile {
        InputComposerContextBuilder.resolveSpeedProfile(speedProfileRaw)
    }

    private var trimmedPrompt: String {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        !trimmedPrompt.isEmpty || !attachments.isEmpty
    }

    private func resolvedScopeInfo(_ sa: SuperagentRuntime, projects: [InputComposerProjectOption]) -> ResolvedComposerScope {
        InputComposerContextBuilder.resolveEffectiveScope(
            selection: scopeSelection,
            activeFilter: appModel.worklistProjectFilter,
            text: prompt,
            knownProjects: projects,
            selectedWorkspace: WorkspaceStore.shared.selected?.path,
            allWorkspaces: WorkspaceStore.shared.projects.map(\.path),
            openTaskScopes: sa.openTasks.map(\.task.scope),
            fallbackDir: appModel.routerDirectory
        )
    }

    private var effectiveScope: String {
        let sa = appModel.superagent
        return resolvedScopeInfo(sa, projects: collectProjectOptions(sa)).path
    }

    private func collectProjectOptions(_ sa: SuperagentRuntime) -> [InputComposerProjectOption] {
        var workspacePaths = WorkspaceStore.shared.projects.map(\.path)
        if case .explicit(let explicitPath) = scopeSelection, !explicitPath.isEmpty {
            workspacePaths.insert(explicitPath, at: 0)
        }
        return InputComposerContextBuilder.collectProjects(
            workspacePaths: workspacePaths,
            taskScopes: WorklistSections.projects(sa.tasks),
            activeFilter: appModel.worklistProjectFilter,
            selectedWorkspacePath: WorkspaceStore.shared.selected?.path
        )
    }

    var body: some View {
        let sa = appModel.superagent
        let projects = collectProjectOptions(sa)
        let scopeInfo = resolvedScopeInfo(sa, projects: projects)
        let currentScope = scopeInfo.path
        let isScopeInferred = scopeInfo.isInferred
        let hasCapsules = !currentScope.isEmpty
            || !referencedTasks.isEmpty
            || !referencedKnowledge.isEmpty
            || !attachments.isEmpty
        let isExpanded = Self.shouldExpandComposer(
            isFocused: inputFocused,
            draft: prompt,
            hasAttachments: !attachments.isEmpty,
            hasReferences: !referencedTasks.isEmpty || !referencedKnowledge.isEmpty,
            isDropTargeted: isDropTargeted,
            sending: sa.sendingToRouter,
            hasFeedback: feedback != nil,
            hasActiveReply: sa.lastDirectReply != nil,
            routeMode: routeMode
        )

        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            VStack(alignment: .leading, spacing: 0) {
                if isExpanded {
                    expandedComposerContent(
                        sa: sa,
                        scope: currentScope,
                        isScopeInferred: isScopeInferred,
                        projects: projects,
                        hasCapsules: hasCapsules
                    )
                    .transition(Theme.Motion.reveal(edge: .top, reduceMotion: reduceMotion))
                } else {
                    quietCommandBar(
                        sa: sa,
                        scope: currentScope,
                        isScopeInferred: isScopeInferred,
                        projects: projects
                    )
                    .transition(.opacity)
                }
            }
            .background(
                isDropTargeted ? Theme.surface2.opacity(0.45) : Theme.surface,
                in: RoundedRectangle(cornerRadius: Theme.Radius.lg)
            )
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg)
                    .stroke(
                        (isDropTargeted || inputFocused) ? Theme.brand : Theme.border,
                        lineWidth: isDropTargeted ? 1.5 : 1
                    )
                    .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: inputFocused)
                    .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: isDropTargeted)
            )
            .animation(Theme.Motion.value(Theme.Motion.panel, reduceMotion: reduceMotion), value: isExpanded)
            .animation(Theme.Motion.value(Theme.Motion.snap, reduceMotion: reduceMotion), value: hasCapsules)
            .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
                handleDropProviders(providers)
            }

            if let reply = sa.lastDirectReply {
                directReplyCard(reply, sa: sa)
                    .transition(Theme.Motion.reveal(edge: .top, reduceMotion: reduceMotion))
            }
        }
        .animation(Theme.Motion.value(Theme.Motion.panel, reduceMotion: reduceMotion), value: sa.lastDirectReply?.id)
        .animation(Theme.Motion.value(Theme.Motion.panel, reduceMotion: reduceMotion), value: isExpanded)
        .onAppear {
            if sa.setupError == nil {
                sa.prewarmInputPipelineIfNeeded()
            }
            for pendingEvent in InputComposerNotificationBridge.shared.drainRecent() {
                applyAttachmentEvent(pendingEvent, sa: sa)
            }
        }
        .onDisappear {
            clearFeedbackTask?.cancel()
            clearFeedbackTask = nil
            clearCopiedTask?.cancel()
            clearCopiedTask = nil
        }
        .onChange(of: appModel.routerInputFocusPulse) { _, _ in
            focusComposer()
        }
        .onChange(of: sa.lastDirectReply?.id) { _, newID in
            if let newID, dismissedReply != nil, dismissedReply?.id != newID {
                dismissedReply = nil
            }
        }
        .onChange(of: appModel.worklistProjectFilter) { _, newFilter in
            if newFilter != nil, scopeSelection == .cleared {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    scopeSelection = .followFilter
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: InputComposerNotificationBridge.attachKnowledgeNotification)) { note in
            guard let event = InputComposerAttachmentEvent.parseAttachKnowledge(note.userInfo) else { return }
            InputComposerNotificationBridge.shared.consumeMatching(event)
            applyAttachmentEvent(event, sa: sa)
        }
        .onReceive(NotificationCenter.default.publisher(for: InputComposerNotificationBridge.attachTaskNotification)) { note in
            guard let event = InputComposerAttachmentEvent.parseAttachTask(note.userInfo) else { return }
            InputComposerNotificationBridge.shared.consumeMatching(event)
            applyAttachmentEvent(event, sa: sa)
        }
        .onExitCommand {
            handleEscape(sa)
        }
    }

    // MARK: - 极简单行命令栏（空闲态，约 44pt）与展开态输入舱

    private func quietCommandBar(
        sa: SuperagentRuntime,
        scope: String,
        isScopeInferred: Bool,
        projects: [InputComposerProjectOption]
    ) -> some View {
        HStack(spacing: Theme.Space.sm) {
            Circle()
                .fill(statusDotColor(sa))
                .frame(width: 6.5, height: 6.5)
                .animation(Theme.Motion.value(Theme.Motion.snap, reduceMotion: reduceMotion), value: statusDotKey(sa))
                .help(sa.routerActivityLine)
                .accessibilityHidden(true)

            Button {
                focusComposer()
            } label: {
                HStack(spacing: 8) {
                    Text("向主管发话，或粘贴截图 / 拖入文件…")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text("⌘L")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 5)
                        .frame(height: 18)
                        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
                        .fixedSize()

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点击或按 ⌘L 展开输入框，向主管发话、粘贴截图或拖入文件")
            .accessibilityLabel("向主管发话，点击展开输入框")

            HStack(spacing: 6) {
                if !scope.isEmpty {
                    compactProjectPill(scope: scope, isInferred: isScopeInferred, projects: projects)
                }

                if let savedReply = dismissedReply {
                    Button {
                        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                            sa.lastDirectReply = savedReply
                            dismissedReply = nil
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("上次速答")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 6))
                    .fixedSize()
                    .help("恢复刚刚收起的主管速答卡")
                }

                supervisorOverflowMenu(sa)

                Button {
                    focusComposer()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 24, height: 24)
                        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 6))
                .fixedSize()
                .help("展开输入框向主管发话")
                .accessibilityLabel("展开输入框")
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 44)
    }

    private func expandedComposerContent(
        sa: SuperagentRuntime,
        scope: String,
        isScopeInferred: Bool,
        projects: [InputComposerProjectOption],
        hasCapsules: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if hasCapsules {
                contextCapsulesBar(sa: sa, scope: scope, isScopeInferred: isScopeInferred)
                    .transition(Theme.Motion.reveal(edge: .top, reduceMotion: reduceMotion))
            }

            editorRow(sa: sa)

            composerToolbar(sa: sa, scope: scope, isScopeInferred: isScopeInferred, projects: projects)

            Hairline()

            statusRow(sa)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func compactProjectPill(
        scope: String,
        isInferred: Bool,
        projects: [InputComposerProjectOption]
    ) -> some View {
        let projName = WorklistSections.projectName(scope)
        return Menu {
            projectPickerMenuItems(scope: scope, projects: projects)
        } label: {
            HStack(spacing: 3) {
                Text("@")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.brand)
                Text(projName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: 120)
                if isInferred {
                    Text("自动")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.button)
        .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 6))
        .menuIndicator(.hidden)
        .fixedSize()
        .help(isInferred ? "自动推导目标项目：\(scope)（点击可切换或清除项目限定）" : "当前目标项目：\(scope)（点击可切换或清除项目限定）")
        .accessibilityLabel("目标项目 \(projName)")
    }

    private func supervisorOverflowMenu(_ sa: SuperagentRuntime) -> some View {
        let isPeeking = sa.routerSession.map { appModel.peekingSessionName == $0 } ?? false
        return Menu {
            if let session = sa.routerSession {
                Button {
                    if isPeeking {
                        appModel.closePeekTerminal()
                    } else if appModel.hasLiveLocalTmuxSession(session) {
                        appModel.peekTerminal(sessionName: session)
                    } else {
                        appModel.openRouter()
                    }
                } label: {
                    Label(
                        isPeeking ? "收起抽屉" : "打开主管抽屉",
                        systemImage: isPeeking ? "rectangle.bottomhalf.inset.filled" : "rectangle.bottomhalf.filled"
                    )
                }

                Button {
                    appModel.restartRouter()
                } label: {
                    Label("重启主管终端", systemImage: "arrow.clockwise")
                }
                .disabled(sa.sendingToRouter)
            } else {
                Button {
                    appModel.openRouter()
                } label: {
                    Label("启动主管终端", systemImage: "terminal")
                }
            }

            if let onManualNewTask {
                Divider()
                Button {
                    onManualNewTask()
                } label: {
                    Label("手动新建任务", systemImage: "plus.rectangle")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isPeeking ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 26, height: 24)
                .background(isPeeking ? Theme.surface2 : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isPeeking ? Theme.border : Color.clear, lineWidth: isPeeking ? 1 : 0)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.button)
        .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 6))
        .menuIndicator(.hidden)
        .fixedSize()
        .help("主管终端与更多操作")
        .accessibilityLabel("更多主管操作")
    }

    // MARK: - 上下文胶囊栏（已选项目、关联任务/经验卡、暂存附件）

    private func contextCapsulesBar(sa: SuperagentRuntime, scope: String, isScopeInferred: Bool) -> some View {
        InputComposerFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            if !scope.isEmpty {
                projectCapsule(scope, isInferred: isScopeInferred)
            }

            ForEach(referencedTasks, id: \.self) { tid in
                taskReferenceCapsule(tid, sa: sa)
            }

            ForEach(Array(referencedKnowledge.enumerated()), id: \.offset) { _, ref in
                knowledgeReferenceCapsule(ref, sa: sa)
            }

            ForEach(attachments) { att in
                attachmentCapsule(att)
            }
        }
    }

    private func projectCapsule(_ scope: String, isInferred: Bool) -> some View {
        let projName = WorklistSections.projectName(scope)
        let helpText = isInferred
            ? "自动推导目标项目目录：\(scope)\n点击在访达中定位，点右侧 × 可清除限定"
            : "目标项目目录：\(scope)\n点击在访达中定位"
        return HStack(spacing: 3) {
            Button {
                revealInFinder(path: scope)
            } label: {
                HStack(spacing: 4) {
                    Text("📁")
                        .font(.system(size: 10.5))
                    Text(projName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if isInferred {
                        Text("自动")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize()
                    }
                }
                .padding(.leading, 7)
                .padding(.trailing, 3)
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpText)

            capsuleRemoveButton(label: "移除项目 \(projName)") {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    scopeSelection = .cleared
                }
            }
        }
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
    }

    private func taskReferenceCapsule(_ taskID: Int64, sa: SuperagentRuntime) -> some View {
        let taskTitle = sa.task(taskID)?.task.title ?? ""
        let tooltip = taskTitle.isEmpty ? "关联任务 A-\(taskID)（点击查看）" : "A-\(taskID) · \(taskTitle)（点击查看任务卡）"
        return HStack(spacing: 3) {
            Button {
                Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                    appModel.openWorklist(task: taskID)
                }
            } label: {
                Text("#A-\(taskID)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.leading, 7)
                    .padding(.trailing, 3)
                    .frame(height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltip)

            capsuleRemoveButton(label: "移除关联任务 A-\(taskID)") {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    referencedTasks.removeAll { $0 == taskID }
                }
            }
        }
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
    }

    private func knowledgeReferenceCapsule(_ ref: KnowledgeRef, sa: SuperagentRuntime) -> some View {
        let matched = sa.knowledge.first { kv in
            switch ref {
            case .task(let tid): return kv.entry.taskID == tid
            case .knowledge(let kid): return kv.entry.id == kid
            }
        }
        let tooltip: String = {
            if let entry = matched?.entry {
                return entry.tldr.isEmpty ? "\(entry.displayLabel) · \(entry.title)" : "\(entry.displayLabel) · \(entry.title)\n\(entry.tldr)"
            }
            if let cachedTitle = attachedKnowledgeTitles[ref], !cachedTitle.isEmpty {
                return "\(ref.label) · \(cachedTitle)"
            }
            return "参考经验 \(ref.label)"
        }()
        return HStack(spacing: 3) {
            Button {
                if let entry = matched?.entry {
                    appModel.openKnowledgeBase(entryID: entry.id)
                } else if case .task(let tid) = ref {
                    appModel.openWorklist(task: tid)
                } else if case .knowledge(let kid) = ref {
                    appModel.openKnowledgeBase(entryID: kid)
                }
            } label: {
                Text("✦ \(ref.label)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.leading, 7)
                    .padding(.trailing, 3)
                    .frame(height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltip)

            capsuleRemoveButton(label: "移除参考经验 \(ref.label)") {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    referencedKnowledge.removeAll { $0 == ref }
                }
            }
        }
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
    }

    private func attachmentCapsule(_ att: InputAttachment) -> some View {
        let sizeText = InputEnvelope.formatByteCount(att.byteCount)
        return HStack(spacing: 3) {
            Button {
                revealInFinder(path: att.path)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: attachmentSymbol(for: att.kind))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                    Text(att.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 168)
                    if !sizeText.isEmpty {
                        Text(sizeText)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize()
                    }
                }
                .padding(.leading, 7)
                .padding(.trailing, 3)
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(att.kind.label)：\(att.path)\n点击在访达中定位预览")

            capsuleRemoveButton(label: "移除附件 \(att.name)") {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    attachments.removeAll { $0.id == att.id }
                }
                DispatchQueue.global(qos: .utility).async {
                    InputPipeStore.removeStagedAttachment(att)
                }
            }
        }
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
    }

    private func capsuleRemoveButton(label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 18, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 4))
        .help(label)
        .accessibilityLabel(label)
    }

    // MARK: - 多行编辑器主行

    private func editorRow(sa: SuperagentRuntime) -> some View {
        let _ = focusMountRetryTick
        let isOrgJoin = attachments.isEmpty && OrgJoinSpec.parse(trimmedPrompt) != nil
        let leadingSymbol: String = {
            if isOrgJoin { return "globe" }
            switch routeMode {
            case .quickAnswer: return "bolt.horizontal"
            case .splitTask: return "checklist"
            case .terminal: return "terminal"
            case .smart: return "sparkles"
            }
        }()

        return HStack(alignment: .top, spacing: Theme.Space.md) {
            Group {
                if sa.sendingToRouter || sa.routerBusy {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                } else {
                    Image(systemName: leadingSymbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.brand)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 16, height: 24)
            .animation(Theme.Motion.value(Theme.Motion.snap, reduceMotion: reduceMotion), value: leadingSymbol)
            .accessibilityHidden(true)

            InputComposerTextView(
                text: $prompt,
                measuredHeight: $editorHeight,
                isFocused: $inputFocused,
                placeholder: placeholderText,
                isDisabled: false,
                onSubmit: { submit() },
                onEscape: { handleEscape(sa) },
                onPasteAttachments: { pasted in
                    appendAttachments(pasted)
                }
            )
            .frame(height: min(max(editorHeight, InputComposerTextView.minHeight), InputComposerTextView.maxHeight))
            .accessibilityLabel("对主管发话、输入多行需求或粘贴截图与接入口令")

            if isDropTargeted {
                Text("松手加入附件")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.brand)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.brand, lineWidth: 1))
                    .transition(.opacity)
            }
        }
        .frame(minHeight: InputComposerTextView.minHeight)
        .onAppear {
            if inputFocused {
                DispatchQueue.main.async {
                    if inputFocused {
                        focusMountRetryTick &+= 1
                    }
                }
            }
        }
    }

    private var placeholderText: String {
        switch routeMode {
        case .smart:
            return "对主管说一句：简单问题秒回，复杂工作拆进清单（Shift+↩ 换行，支持粘贴截图与拖入文件）…"
        case .quickAnswer:
            return "问主管一个问题（直接在下方展示 Markdown 速答，Shift+↩ 换行）…"
        case .splitTask:
            return "描述要推进的多行需求或粘贴报错日志（自动拆解进工作清单，Shift+↩ 换行）…"
        case .terminal:
            return "输入发往后台主管终端的内容（保留完整多行格式与附件，Shift+↩ 换行）…"
        }
    }

    // MARK: - 工具与提交控制栏

    private func composerToolbar(
        sa: SuperagentRuntime,
        scope: String,
        isScopeInferred: Bool,
        projects: [InputComposerProjectOption]
    ) -> some View {
        let totalRefs = referencedTasks.count + referencedKnowledge.count
        let submitTitle = InputComposerContextBuilder.submitButtonTitle(
            text: prompt,
            hasAttachments: !attachments.isEmpty,
            mode: routeMode,
            autoAssign: autoAssign,
            isSending: sa.sendingToRouter
        )

        return HStack(spacing: Theme.Space.sm) {
            // 左侧工具组：附件 · @项目 · #引用 · 分流模式 · 极速引擎档位
            HStack(spacing: 4) {
                Button {
                    pickAttachmentFiles()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "paperclip")
                            .font(.system(size: 11, weight: .medium))
                        Text(attachments.isEmpty ? "附件" : "附件 \(attachments.count)")
                            .font(.system(size: 11.5, weight: attachments.isEmpty ? .regular : .medium))
                    }
                    .foregroundStyle(attachments.isEmpty ? Theme.textSecondary : Theme.textPrimary)
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 6))
                .disabled(sa.sendingToRouter)
                .help("选择本地文件、图片或目录作为附件（也支持直接 ⌘V 粘贴截图或拖入文件）")

                projectPickerMenu(scope: scope, isInferred: isScopeInferred, projects: projects)
                    .disabled(sa.sendingToRouter)

                referencePickerMenu(sa: sa, totalRefs: totalRefs)
                    .disabled(sa.sendingToRouter)

                routeModePickerMenu()
                    .disabled(sa.sendingToRouter)

                speedProfilePickerMenu(sa: sa)
                    .disabled(sa.sendingToRouter)
            }

            Spacer(minLength: 8)

            // 右侧控制与提交组：「拆完直接派单」开关胶囊 + 自适应主提交 / 停止按钮
            HStack(spacing: Theme.Space.sm) {
                Button {
                    Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                        autoAssign.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: autoAssign ? "bolt.fill" : "circle")
                            .font(.system(size: autoAssign ? 10 : 8.5, weight: .semibold))
                            .foregroundStyle(autoAssign ? Theme.Status.attention : Theme.textTertiary)
                        Text("拆完直接派单")
                            .font(.system(size: 11.5, weight: autoAssign ? .semibold : .regular))
                            .foregroundStyle(autoAssign ? Theme.textPrimary : Theme.textSecondary)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        autoAssign ? Theme.Status.attention.opacity(0.13) : Theme.chrome,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(autoAssign ? Theme.Status.attention.opacity(0.55) : Theme.border, lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: !autoAssign, cornerRadius: 6))
                .disabled(sa.sendingToRouter)
                .help("默认由主管智能判断（把握 ≥90% 自动敲定推进人直接执行，拿不准才留待确认）；开启此开关则忽略把握度一律直接派单")
                .accessibilityLabel("拆完直接派单，当前\(autoAssign ? "已开启" : "已关闭")")

                if sa.sendingToRouter {
                    Button {
                        stopPipeline(sa)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("停止")
                        }
                        .foregroundStyle(Theme.Status.error)
                        .padding(.horizontal, 4)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("立即停止当前生成")
                    .accessibilityLabel("停止")
                } else {
                    Button {
                        submit()
                    } label: {
                        Text(submitTitle)
                            .contentTransition(.opacity)
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!canSubmit)
                    .animation(Theme.Motion.value(Theme.Motion.snap, reduceMotion: reduceMotion), value: submitTitle)
                }
            }
            .fixedSize()
        }
        .frame(minHeight: 24)
    }

    @ViewBuilder
    private func projectPickerMenuItems(scope: String, projects: [InputComposerProjectOption]) -> some View {
        let hasScope = !scope.isEmpty
        if projects.isEmpty {
            Text("暂无已记录的项目目录")
        } else {
            Section("已知项目") {
                ForEach(projects) { proj in
                    Button {
                        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                            scopeSelection = .explicit(proj.path)
                        }
                    } label: {
                        HStack {
                            Text(proj.name)
                            if proj.path == scope {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
        Divider()
        Button("选择其他目录…") {
            if let chosen = pickProjectDirectory(initialPath: scope) {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    scopeSelection = .explicit(chosen)
                }
            }
        }
        if let filterPath = appModel.worklistProjectFilter, !filterPath.isEmpty, filterPath != scope {
            Button("跟随当前列表筛选（\(WorklistSections.projectName(filterPath))）") {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    scopeSelection = .followFilter
                }
            }
        } else if scopeSelection == .cleared && appModel.worklistProjectFilter == nil {
            Button("恢复自动项目推导") {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    scopeSelection = .followFilter
                }
            }
        }
        if hasScope {
            Divider()
            Button("清除项目限定") {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    scopeSelection = .cleared
                }
            }
        }
    }

    private func projectPickerMenu(scope: String, isInferred: Bool, projects: [InputComposerProjectOption]) -> some View {
        let hasScope = !scope.isEmpty
        let labelText = hasScope ? WorklistSections.projectName(scope) : "项目"
        return Menu {
            projectPickerMenuItems(scope: scope, projects: projects)
        } label: {
            HStack(spacing: 3) {
                Text("@")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(hasScope ? Theme.brand : Theme.textTertiary)
                Text(labelText)
                    .font(.system(size: 11.5, weight: hasScope ? .medium : .regular))
                    .foregroundStyle(hasScope ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: 110)
                if hasScope && isInferred {
                    Text("自动")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(hasScope ? (isInferred ? "自动推导目标项目：\(scope)（可切换或清除项目限定）" : "当前目标项目：\(scope)") : "指定目标项目目录（@ 项目）")
    }

    private func referencePickerMenu(sa: SuperagentRuntime, totalRefs: Int) -> some View {
        let recentTasks = recentReferenceableTasks(sa)
        let topKnowledge = Array(sa.knowledge.prefix(10))

        return Menu {
            if recentTasks.isEmpty && topKnowledge.isEmpty {
                Text("暂无可引用的任务或知识卡")
            } else {
                if !recentTasks.isEmpty {
                    Section("近期任务") {
                        ForEach(recentTasks) { tv in
                            let selected = referencedTasks.contains(tv.id)
                            Button {
                                toggleTaskReference(tv.id)
                            } label: {
                                HStack {
                                    Text("\(tv.task.label) · \(clippedMenuTitle(tv.task.title))")
                                    if selected {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }

                if !topKnowledge.isEmpty {
                    Section("经验与知识卡") {
                        ForEach(topKnowledge) { kv in
                            let ref: KnowledgeRef = kv.entry.taskID.map { .task($0) } ?? .knowledge(kv.entry.id)
                            let selected = referencedKnowledge.contains(ref)
                            Button {
                                toggleKnowledgeReference(ref)
                            } label: {
                                HStack {
                                    Text("✦ \(kv.entry.displayLabel) · \(clippedMenuTitle(kv.entry.title))")
                                    if selected {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }

                if totalRefs > 0 {
                    Divider()
                    Button("清空已选引用") {
                        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                            referencedTasks.removeAll()
                            referencedKnowledge.removeAll()
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text("#")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(totalRefs > 0 ? Theme.brand : Theme.textTertiary)
                Text(totalRefs > 0 ? "引用 \(totalRefs)" : "引用")
                    .font(.system(size: 11.5, weight: totalRefs > 0 ? .medium : .regular))
                    .foregroundStyle(totalRefs > 0 ? Theme.textPrimary : Theme.textSecondary)
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("关联近期任务或历史经验卡作为上下文（# 引用）")
    }

    private func routeModePickerMenu() -> some View {
        let isCustomMode = routeMode != .smart
        return Menu {
            ForEach(InputRouteMode.allCases, id: \.self) { mode in
                Button {
                    Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                        routeMode = mode
                    }
                } label: {
                    HStack {
                        Text(mode.label)
                        if mode == routeMode {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isCustomMode ? Theme.brand : Theme.textTertiary)
                Text(routeMode.label)
                    .font(.system(size: 11.5, weight: isCustomMode ? .medium : .regular))
                    .foregroundStyle(isCustomMode ? Theme.textPrimary : Theme.textSecondary)
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("选择输入分流模式：默认「智能分流」（简单直答 / 复杂拆单）")
    }

    private func speedProfilePickerMenu(sa: SuperagentRuntime) -> some View {
        let current = speedProfile
        let isFastDefault = current == .fastAgy
        return Menu {
            ForEach(InputSpeedProfile.allCases, id: \.self) { profile in
                Button {
                    Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                        speedProfileRaw = profile.rawValue
                    }
                    if profile == .fastAgy {
                        sa.prewarmInputPipelineIfNeeded()
                    }
                } label: {
                    HStack {
                        Text(InputComposerContextBuilder.speedProfileMenuTitle(profile))
                        if profile == current {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Text(InputComposerContextBuilder.speedProfileCapsuleTitle(current))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isFastDefault ? Theme.textPrimary : Theme.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("选择输入舱分流与速答引擎档位：默认「预热极速」（不影响执行工单的重度模型）")
    }

    // MARK: - 第二行：简洁状态回声条 + 快捷动作

    private func statusRow(_ sa: SuperagentRuntime) -> some View {
        let dotColor = statusDotColor(sa)
        let dotState = statusDotKey(sa)
        let messageKey = feedback.map { "fb:\($0.id.uuidString)" } ?? "act:\(sa.routerActivityLine)"
        return HStack(spacing: Theme.Space.sm) {
            Circle()
                .fill(dotColor)
                .frame(width: 6.5, height: 6.5)
                .animation(Theme.Motion.value(Theme.Motion.snap, reduceMotion: reduceMotion), value: dotState)
                .accessibilityHidden(true)

            Group {
                if let fb = feedback {
                    HStack(spacing: 6) {
                        Text(fb.message)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(fb.ok ? Theme.Status.positive : Theme.Status.error)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(fb.message)

                        if let firstID = fb.createdTaskIDs.first {
                            Button {
                                Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                                    appModel.openWorklist(task: firstID)
                                }
                            } label: {
                                Text("查看 A-\(firstID)")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Theme.textPrimary)
                                    .padding(.horizontal, 7)
                                    .frame(height: 20)
                                    .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 5))
                                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                                    .contentShape(RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                            .fixedSize()
                            .help("打开任务卡 A-\(firstID)")

                            if fb.autoAssigned {
                                Button {
                                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                                        Self.undoAutoAssignedTasks(ids: fb.createdTaskIDs, sa: sa, appModel: appModel)
                                        dismissFeedback()
                                    }
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "arrow.uturn.backward")
                                            .font(.system(size: 9.5, weight: .semibold))
                                        Text("撤回改派")
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                    .foregroundStyle(Theme.textPrimary)
                                    .padding(.horizontal, 7)
                                    .frame(height: 20)
                                    .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 5))
                                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                                    .contentShape(RoundedRectangle(cornerRadius: 5))
                                }
                                .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                                .fixedSize()
                                .help("停止刚派出的工单并回到待分配状态重新指定执行人")
                            }
                        }

                        Button {
                            dismissFeedback()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 4))
                        .help("关闭提示")
                        .accessibilityLabel("关闭提示")
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(sa.routerActivityLine)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(sa.routerActivityLine)

                        if sa.lastDirectReply == nil, !sa.sendingToRouter, let savedReply = dismissedReply {
                            Button {
                                Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                                    sa.lastDirectReply = savedReply
                                    dismissedReply = nil
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "sparkles")
                                        .font(.system(size: 9.5, weight: .semibold))
                                    Text("展开上次速答")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.horizontal, 7)
                                .frame(height: 20)
                                .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                                .contentShape(RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                            .fixedSize()
                            .help("恢复刚刚收起的主管速答卡")
                        }
                    }
                }
            }
            .id(messageKey)
            .transition(.opacity)
            .animation(Theme.Motion.value(Theme.Motion.echo, reduceMotion: reduceMotion), value: messageKey)

            Spacer(minLength: 8)

            supervisorOverflowMenu(sa)
        }
        .frame(minHeight: 24)
    }

    // MARK: - 原位展开「主管速答卡」

    private func directReplyCard(_ reply: DirectSupervisorReply, sa: SuperagentRuntime) -> some View {
        let isCopied = copiedReplyID == reply.id
        let summary = InputComposerContextBuilder.questionSummary(reply.question)
        let answerEmpty = reply.answerMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: Theme.Space.sm) {
                if reply.isStreaming {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("✦ 主管正在回答…")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.brand)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                    .fixedSize()
                } else {
                    Text("✦ 主管速答")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.brand)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                        .fixedSize()
                }

                Text(summary)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(reply.question)

                Spacer(minLength: 8)

                if reply.isStreaming {
                    Button {
                        stopPipeline(sa)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("停止")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(Theme.Status.error)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.Status.error.opacity(0.45), lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 6))
                    .fixedSize()
                    .help("立即停止主管流式回答")
                    .accessibilityLabel("停止")
                } else {
                    HStack(spacing: 6) {
                        Button {
                            followUpOnReply(reply, sa: sa)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrowshape.turn.up.left")
                                    .font(.system(size: 10, weight: .medium))
                                Text("追问")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 7)
                            .frame(height: 24)
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                        .help("保留当前速答上下文并聚焦输入框继续追问")

                        Button {
                            copyReplyMarkdown(reply)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10, weight: .medium))
                                Text(isCopied ? "已复制" : "复制")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(isCopied ? Theme.Status.positive : Theme.textSecondary)
                            .padding(.horizontal, 7)
                            .frame(height: 24)
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                        .help("复制完整 Markdown 回答")

                        Button {
                            promoteReply(reply, sa: sa)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus.rectangle.on.folder")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("转为清单任务")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 6))
                        .help(autoAssign ? "升级为工作清单任务并按建议角色自动派单" : "将本次提问与速答参考升级为工作清单任务")

                        Button {
                            Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                                rememberDismissedReply(reply)
                                sa.dismissDirectReply()
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                                .frame(width: 24, height: 24)
                                .contentShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                        .help("收起速答卡（可在状态栏点「展开上次速答」恢复）")
                        .accessibilityLabel("收起速答卡")
                    }
                    .fixedSize()
                }
            }
            .animation(Theme.Motion.value(Theme.Motion.snap, reduceMotion: reduceMotion), value: reply.isStreaming)

            Hairline()

            if reply.isStreaming && answerEmpty {
                Text("正在思考并流式组织回答…")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.vertical, 4)
            } else {
                ViewThatFits(in: .vertical) {
                    PaperMarkdownView(text: reply.answerMarkdown, style: .body)
                        .fixedSize(horizontal: false, vertical: true)

                    ScrollView(.vertical, showsIndicators: true) {
                        PaperMarkdownView(text: reply.answerMarkdown, style: .body)
                            .padding(.trailing, 4)
                    }
                }
                .frame(maxHeight: 320)
            }

            if !reply.suggestedItems.isEmpty && !reply.isStreaming {
                Hairline()
                VStack(alignment: .leading, spacing: 6) {
                    Text("建议执行项预览")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Theme.textTertiary)
                    InputComposerFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(Array(reply.suggestedItems.enumerated()), id: \.offset) { idx, itemText in
                            HStack(spacing: 4) {
                                Text("\(idx + 1).")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Theme.textTertiary)
                                Text(itemText)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
                            .help(itemText)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg)
                .stroke(Theme.border, lineWidth: 1)
        )
    }

    // MARK: - 状态辅助与交互动作

    private func statusDotKey(_ sa: SuperagentRuntime) -> Int {
        if let fb = feedback { return fb.ok ? 10 : 11 }
        if sa.routerBusy || sa.sendingToRouter { return 2 }
        if sa.routerSession != nil { return 1 }
        return 0
    }

    private func statusDotColor(_ sa: SuperagentRuntime) -> Color {
        if let fb = feedback {
            return fb.ok ? Theme.Status.positive : Theme.Status.error
        }
        if sa.routerBusy || sa.sendingToRouter {
            return Theme.Status.attention
        }
        if sa.routerSession != nil {
            return Theme.Status.positive
        }
        return Theme.Colors.pewter
    }

    private func attachmentSymbol(for kind: InputAttachment.Kind) -> String {
        switch kind {
        case .image: return "photo"
        case .directory: return "folder.fill"
        case .snippet: return "doc.text"
        case .file: return "doc"
        }
    }

    private func clippedMenuTitle(_ raw: String) -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.count > 28 ? String(clean.prefix(28)) + "…" : clean
    }

    private func recentReferenceableTasks(_ sa: SuperagentRuntime) -> [TaskView] {
        let openList = sa.openTasks.sorted { $0.id > $1.id }
        let closedList = sa.tasks
            .filter { !$0.task.isOpen }
            .sorted { $0.task.updatedAt > $1.task.updatedAt }
        return Array((openList + closedList).prefix(10))
    }

    private func toggleTaskReference(_ taskID: Int64) {
        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
            if let idx = referencedTasks.firstIndex(of: taskID) {
                referencedTasks.remove(at: idx)
            } else {
                referencedTasks.append(taskID)
            }
        }
    }

    private func toggleKnowledgeReference(_ ref: KnowledgeRef) {
        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
            if let idx = referencedKnowledge.firstIndex(of: ref) {
                referencedKnowledge.remove(at: idx)
            } else {
                referencedKnowledge.append(ref)
            }
        }
    }

    private func appendAttachments(_ items: [InputAttachment]) {
        guard !items.isEmpty else { return }
        let existingPaths = Set(attachments.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path })
        let fresh = items.filter { !existingPaths.contains(URL(fileURLWithPath: $0.path).standardizedFileURL.path) }
        guard !fresh.isEmpty else { return }
        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
            attachments.append(contentsOf: fresh)
        }
    }

    @MainActor
    private final class DropSink {
        let handleFileURL: (URL) -> Void
        let handleAttachment: (InputAttachment) -> Void

        init(
            handleFileURL: @escaping (URL) -> Void,
            handleAttachment: @escaping (InputAttachment) -> Void
        ) {
            self.handleFileURL = handleFileURL
            self.handleAttachment = handleAttachment
        }
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty, !appModel.superagent.sendingToRouter else { return false }
        var accepted = false
        let fileType = UTType.fileURL.identifier
        let pngType = UTType.png.identifier
        let tiffType = UTType.tiff.identifier
        let imageType = UTType.image.identifier
        let sink = DropSink(
            handleFileURL: { fileURL in
                let staged = InputComposerPasteHandler.stageDroppedURLs([fileURL], existing: attachments)
                appendAttachments(staged)
            },
            handleAttachment: { att in
                appendAttachments([att])
            }
        )

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(fileType) {
                accepted = true
                provider.loadItem(forTypeIdentifier: fileType, options: nil) { item, _ in
                    let resolved: URL? = {
                        if let u = item as? URL { return u }
                        if let data = item as? Data { return URL(dataRepresentation: data, relativeTo: nil) }
                        if let str = item as? String { return URL(string: str) }
                        return nil
                    }()
                    guard let fileURL = resolved, fileURL.isFileURL else { return }
                    Task { @MainActor in
                        sink.handleFileURL(fileURL)
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(pngType)
                        || provider.hasItemConformingToTypeIdentifier(tiffType)
                        || provider.hasItemConformingToTypeIdentifier(imageType) {
                let targetType = provider.hasItemConformingToTypeIdentifier(pngType)
                    ? pngType
                    : (provider.hasItemConformingToTypeIdentifier(tiffType) ? tiffType : imageType)
                accepted = true
                provider.loadDataRepresentation(forTypeIdentifier: targetType) { data, _ in
                    guard let data, !data.isEmpty,
                          let att = InputComposerPasteHandler.stageImageData(data, preferredPrefix: "截图") else {
                        return
                    }
                    Task { @MainActor in
                        sink.handleAttachment(att)
                    }
                }
            }
        }
        return accepted
    }

    private func pickAttachmentFiles() {
        let panel = NSOpenPanel()
        panel.title = "选择要附带给主管的文件、截图或目录"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        if !effectiveScope.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: effectiveScope)
        }
        guard panel.runModal() == .OK else { return }
        let staged = InputComposerPasteHandler.stageDroppedURLs(panel.urls, existing: attachments)
        appendAttachments(staged)
    }

    private func pickProjectDirectory(initialPath: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = "选择目标项目目录"
        panel.message = "执行 Agent 将在该项目目录中处理相关清单项"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if !initialPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: initialPath)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.standardizedFileURL.path
    }

    private func revealInFinder(path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: expanded)])
    }

    private func applyAttachmentEvent(_ event: InputComposerAttachmentEvent, sa: SuperagentRuntime) {
        let currentScopeInfo = resolvedScopeInfo(sa, projects: collectProjectOptions(sa))
        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
            switch event {
            case .knowledge(let id, let title, let scope):
                let matchedTaskRef = sa.knowledge
                    .first(where: { $0.entry.id == id })?
                    .entry.taskID
                    .map { KnowledgeRef.task($0) }
                let ref = KnowledgeRef.knowledge(id)
                let alreadyReferenced = referencedKnowledge.contains(ref)
                    || (matchedTaskRef.map { referencedKnowledge.contains($0) } ?? false)
                if !alreadyReferenced {
                    referencedKnowledge.append(ref)
                }
                if !title.isEmpty {
                    attachedKnowledgeTitles[ref] = title
                }
                if !scope.isEmpty && (currentScopeInfo.path.isEmpty || currentScopeInfo.isInferred) {
                    scopeSelection = .custom(scope)
                }
                inputFocused = true

            case .task(let tid):
                if !referencedTasks.contains(tid) {
                    referencedTasks.append(tid)
                }
                if let tv = sa.task(tid) {
                    let taskScope = InputComposerScopeSelection.cleanPath(tv.task.scope)
                    if !taskScope.isEmpty && (currentScopeInfo.path.isEmpty || currentScopeInfo.isInferred) {
                        scopeSelection = .custom(taskScope)
                    }
                }
                inputFocused = true
            }
        }
    }

    private func rememberDismissedReply(_ reply: DirectSupervisorReply) {
        var snapshot = reply
        snapshot.isStreaming = false
        guard !snapshot.answerMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        dismissedReply = snapshot
    }

    private func followUpOnReply(_ reply: DirectSupervisorReply, sa: SuperagentRuntime) {
        let replyScope = InputComposerScopeSelection.cleanPath(reply.scope)
        let currentScopeInfo = resolvedScopeInfo(sa, projects: collectProjectOptions(sa))
        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
            if !replyScope.isEmpty && (currentScopeInfo.path.isEmpty || currentScopeInfo.isInferred) {
                scopeSelection = .custom(replyScope)
            }
            inputFocused = true
        }
    }

    private func focusComposer() {
        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
            inputFocused = true
        }
    }

    private func handleEscape(_ sa: SuperagentRuntime) {
        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
            if inputFocused {
                inputFocused = false
            }
            if let currentReply = sa.lastDirectReply, trimmedPrompt.isEmpty {
                rememberDismissedReply(currentReply)
                sa.dismissDirectReply()
            }
        }
    }

    private func copyReplyMarkdown(_ reply: DirectSupervisorReply) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reply.answerMarkdown, forType: .string)
        clearCopiedTask?.cancel()
        Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) {
            copiedReplyID = reply.id
        }
        let targetID = reply.id
        clearCopiedTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled, copiedReplyID == targetID else { return }
            Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) {
                copiedReplyID = nil
            }
            clearCopiedTask = nil
        }
    }

    private func promoteReply(_ reply: DirectSupervisorReply, sa: SuperagentRuntime) {
        var createdID: Int64?
        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
            createdID = sa.promoteDirectReplyToTask(reply, autoAssign: autoAssign)
        }
        if let id = createdID {
            if dismissedReply?.id == reply.id {
                dismissedReply = nil
            }
            let didAutoAssign = autoAssign && (sa.task(id)?.items.contains(where: { $0.assignee != .unassigned }) ?? false)
            showFeedback(
                ok: true,
                message: "已转为清单任务 A-\(id)",
                createdTaskIDs: [id],
                autoAssigned: didAutoAssign
            )
        } else if let err = sa.actionError {
            showFeedback(ok: false, message: err)
        }
    }

    private func stopPipeline(_ sa: SuperagentRuntime) {
        cancelledByUser = true
        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
            sa.cancelInputPipeline()
            if let draft = lastSubmittedDraft, trimmedPrompt.isEmpty && attachments.isEmpty {
                prompt = draft.text
                attachments = draft.attachments
                referencedTasks = draft.referencedTasks
                referencedKnowledge = draft.referencedKnowledge
                if case .explicit = draft.scopeSelection {
                    scopeSelection = draft.scopeSelection
                }
            }
            lastSubmittedDraft = nil
        }
        dismissFeedback()
    }

    private func submit() {
        let sa = appModel.superagent
        let projectOptions = collectProjectOptions(sa)
        let currentScope = resolvedScopeInfo(sa, projects: projectOptions).path
        let currentSpeed = speedProfile
        let envelope = InputComposerContextBuilder.buildEnvelope(
            text: prompt,
            scope: currentScope,
            referencedTasks: referencedTasks,
            referencedKnowledge: referencedKnowledge,
            attachments: attachments,
            autoAssign: autoAssign,
            mode: routeMode,
            speedProfile: currentSpeed,
            knownProjects: projectOptions,
            knownTaskIDs: sa.loaded ? Set(sa.tasks.map(\.id)) : nil,
            knownKnowledge: sa.loaded ? Set(sa.knowledge.map(\.entry.id)) : nil,
            allowInlineScope: scopeSelection != .cleared
        )
        guard envelope.hasContent, !sa.sendingToRouter else { return }

        cancelledByUser = false
        lastSubmittedDraft = SubmittedDraft(
            text: prompt,
            attachments: attachments,
            referencedTasks: referencedTasks,
            referencedKnowledge: referencedKnowledge,
            scopeSelection: scopeSelection
        )

        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
            prompt = ""
            editorHeight = InputComposerTextView.minHeight
            attachments.removeAll()
            referencedTasks.removeAll()
            referencedKnowledge.removeAll()
            if case .explicit = scopeSelection {
                scopeSelection = .followFilter
            }
        }

        dismissFeedback()
        let dir = appModel.routerDirectory
        let knownProjects = projectOptions.map { (name: $0.name, path: $0.path) }

        Task { @MainActor in
            let outcome = await sa.submitInputPipeline(
                envelope,
                routerDir: dir,
                knownProjects: knownProjects
            )
            if outcome.ok {
                lastSubmittedDraft = nil
                if case .tasksCreated(let ids, let isAutoAssigned) = outcome.kind {
                    showFeedback(
                        ok: true,
                        message: outcome.message,
                        createdTaskIDs: ids,
                        autoAssigned: isAutoAssigned
                    )
                } else {
                    showFeedback(ok: true, message: outcome.message)
                }
            } else if cancelledByUser {
                dismissFeedback()
            } else {
                if let draft = lastSubmittedDraft, trimmedPrompt.isEmpty && attachments.isEmpty {
                    Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                        prompt = draft.text
                        attachments = draft.attachments
                        referencedTasks = draft.referencedTasks
                        referencedKnowledge = draft.referencedKnowledge
                        if case .explicit = draft.scopeSelection {
                            scopeSelection = draft.scopeSelection
                        }
                    }
                }
                lastSubmittedDraft = nil
                showFeedback(ok: false, message: outcome.message)
            }
        }
    }

    static func feedbackDurationNanoseconds(createdTaskIDs: [Int64], autoAssigned: Bool) -> UInt64 {
        guard !createdTaskIDs.isEmpty else { return 5_000_000_000 }
        return autoAssigned ? 12_000_000_000 : 8_000_000_000
    }

    private func showFeedback(
        ok: Bool,
        message: String,
        createdTaskIDs: [Int64] = [],
        autoAssigned: Bool = false
    ) {
        clearFeedbackTask?.cancel()
        let entry = Feedback(
            ok: ok,
            message: message,
            createdTaskIDs: createdTaskIDs,
            autoAssigned: autoAssigned
        )
        feedback = entry
        let durationNs = Self.feedbackDurationNanoseconds(
            createdTaskIDs: createdTaskIDs,
            autoAssigned: autoAssigned
        )
        clearFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled, feedback?.id == entry.id else { return }
            feedback = nil
            clearFeedbackTask = nil
        }
    }

    private func dismissFeedback() {
        clearFeedbackTask?.cancel()
        clearFeedbackTask = nil
        feedback = nil
    }
}

/// 「我的工作 · 主管」标签内嵌的真实可交互 SwiftTerm 主管实时终端视图。
struct EmbeddedRouterTerminalView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init() {}

    var body: some View {
        let sa = appModel.superagent
        let conn = appModel.routerConnection
        let healthyConn: ConnectionSession? = {
            guard let conn, !conn.isEnded, conn.connectError == nil else { return nil }
            return conn
        }()
        let disconnected = conn?.isEnded == true || conn?.connectError != nil
        VStack(spacing: 0) {
            controlBar(sa: sa, conn: healthyConn)
            Hairline()
            Group {
                if let healthyConn {
                    TerminalContent(conn: healthyConn)
                } else {
                    connectingPlaceholder(sa: sa, disconnected: disconnected)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if sa.setupError == nil {
                appModel.ensureRouterReady()
            } else {
                appModel.syncEmbeddedRouterViewing()
            }
        }
        .onChange(of: appModel.routerConnection?.id) { _, _ in
            appModel.syncEmbeddedRouterViewing()
        }
        .onChange(of: sa.routerSession) { _, session in
            if session == nil, sa.setupError == nil {
                appModel.scheduleRouterAutoHeal()
            }
        }
        .onChange(of: conn?.isEnded) { _, ended in
            if ended == true, sa.setupError == nil {
                appModel.scheduleRouterAutoHeal()
            }
        }
        .onChange(of: conn?.connectError) { _, err in
            if err != nil, sa.setupError == nil {
                appModel.scheduleRouterAutoHeal()
            }
        }
    }

    private func controlBar(sa: SuperagentRuntime, conn: ConnectionSession?) -> some View {
        let isBusy = sa.routerBusy || sa.sendingToRouter
        let dotColor: Color = isBusy
            ? Theme.Status.attention
            : (conn != nil ? Theme.Status.positive : Theme.Colors.pewter)
        let dir = appModel.routerDirectory
        let subtitle = isBusy ? sa.routerActivityLine : Self.abbreviatedPath(dir)
        let subtitleHelp = isBusy ? sa.routerActivityLine : dir

        return HStack(spacing: Theme.Space.md) {
            HStack(spacing: Theme.Space.sm) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .animation(Theme.Motion.value(Theme.Motion.snap, reduceMotion: reduceMotion), value: isBusy ? 2 : (conn != nil ? 1 : 0))
                    .accessibilityHidden(true)

                Text("主管 · \(sa.settings.codingAgent.label)")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize()

                Text("·")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)

                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(isBusy ? Theme.textSecondary : Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(isBusy ? .tail : .middle)
                    .help(subtitleHelp)
            }
            .frame(minWidth: 0)

            Spacer(minLength: 12)

            HStack(spacing: Theme.Space.sm) {
                Button {
                    appModel.showHistoryViewer()
                } label: {
                    Label("查看历史", systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 11.5))
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: conn?.primaryPane != nil, cornerRadius: 5))
                .foregroundStyle(conn?.primaryPane != nil ? Theme.textSecondary : Theme.textTertiary)
                .disabled(conn?.primaryPane == nil)
                .help("查看主管终端完整滚屏历史（⌘⇧H）")

                Button {
                    appModel.restartRouter()
                } label: {
                    Label("重启主管", systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5))
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: !sa.sendingToRouter, cornerRadius: 5))
                .foregroundStyle(Theme.textSecondary)
                .disabled(sa.sendingToRouter)
                .help("重启主管实时终端会话")

                Button {
                    appModel.openWorklistSettings(.router)
                } label: {
                    Label("主管设置", systemImage: "slider.horizontal.3")
                        .font(.system(size: 11.5))
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                .foregroundStyle(Theme.textSecondary)
                .help("打开主管与 Agent 设置")
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .frame(height: 37)
        .background(Theme.surface)
    }

    private func connectingPlaceholder(sa: SuperagentRuntime, disconnected: Bool) -> some View {
        VStack(spacing: Theme.Space.lg) {
            ProgressView()
                .controlSize(.regular)
            Text(disconnected ? "检测到主管连接中断，正在自动恢复…" : "正在连接主管实时终端…")
                .font(Theme.Font.headerTitle)
                .foregroundStyle(Theme.textPrimary)
            Text(sa.routerActivityLine)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button {
                appModel.ensureRouterReady()
            } label: {
                Label("立即重连主管", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
        .padding(Theme.Space.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
    }

    private static func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
