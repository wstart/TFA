import AppKit
import SwiftUI
import SuperagentCore

// MARK: - 探索图谱右侧滑出详情与就地动作抽屉（360pt 纸面检查器）

struct ExplorationNodeDrawer: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let view: TaskView
    let graph: TaskExplorationGraph
    let projected: TaskExplorationGraphLayout.ProjectedGraph
    let node: ExplorationNode
    let editable: Bool
    let isDigestExpanded: Bool
    let digestBackStack: [String]
    let onClose: () -> Void
    let onSelectNode: (_ id: String, _ pushCurrentAsDigestBack: Bool) -> Void
    let onNavigateBackDigest: () -> Void
    let onToggleDigestExpansion: (String) -> Void
    let onAssign: () -> Void
    let onEditItemSummary: (Item) -> Void
    var onAfterNavigation: (() -> Void)? = nil

    @State private var copiedOrigin = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

            Hairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    bodyContent
                }
                .id(node.id)
                .transition(.opacity)
                .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: node.id)
                .padding(16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if hasFooterActions {
                Hairline()
                footerActions
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(Theme.surface)
            }
        }
        .frame(width: 360)
        .frame(maxHeight: .infinity)
        .background(Theme.surface)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Theme.border)
                .frame(width: 1)
                .accessibilityHidden(true)
        }
        .onChange(of: node.id) { _, _ in
            copiedOrigin = false
            copyResetTask?.cancel()
        }
    }

    // MARK: - 顶部识别区

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !digestBackStack.isEmpty {
                Button {
                    onNavigateBackDigest()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                        Text("返回历史摘要")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: true))
                .accessibilityLabel("返回历史摘要")
            }

            HStack(alignment: .center, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: ExplorationNodeVisual.symbol(for: node))
                        .font(.system(size: 10, weight: .semibold))
                    Text(node.badge.isEmpty ? node.kind.badgeTitle : node.badge)
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(ExplorationNodeVisual.badgeForeground(for: node))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ExplorationNodeVisual.badgeBackground(for: node), in: RoundedRectangle(cornerRadius: 5))
                .fixedSize()

                if !node.subBadge.isEmpty {
                    Text(node.subBadge)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if node.isReadonly || node.kind == .inherited {
                    Text("只读溯源")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(Theme.accent.opacity(0.28), in: RoundedRectangle(cornerRadius: 4))
                        .fixedSize()
                }

                Spacer(minLength: 4)

                if !node.statusText.isEmpty {
                    StateTag(text: node.statusText, tint: node.tone.tint)
                        .fixedSize()
                }

                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: true))
                .help("关闭详情抽屉 (Esc)")
                .accessibilityLabel("关闭详情抽屉")
            }

            Text(node.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if let ts = node.timestamp, ts > 0 {
                Text(Self.formatTime(ts))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }

    // MARK: - 中部高信噪比事实区

    @ViewBuilder
    private var bodyContent: some View {
        switch node.kind {
        case .origin:
            originBody
        case .goal:
            goalBody
        case .intent:
            intentBody
        case .fact:
            factBody
        case .finding:
            findingBody
        case .inherited:
            inheritedBody
        case .digest:
            digestBody
        }
    }

    private var originBody: some View {
        let t = view.task
        let fullText = nonEmpty(node.detail, fallback: node.summary)
        return VStack(alignment: .leading, spacing: 12) {
            if !fullText.isEmpty {
                drawerSection("请求原文") {
                    PaperMarkdownView(text: fullText, style: .compact)
                }
            }
            drawerSection("任务信息") {
                VStack(alignment: .leading, spacing: 6) {
                    metaRow("编号", t.label)
                    metaRow("来源", t.source.label)
                    if !t.scope.isEmpty {
                        metaRow("目录", tilde(t.scope), mono: true)
                    }
                    metaRow("优先级", t.priority.label)
                    if let due = t.due {
                        metaRow("截止", DueText.long(due))
                    }
                }
            }
        }
    }

    private var goalBody: some View {
        let item = matchedItem
        let summaryText = nonEmpty(node.detail, fallback: node.summary)
        return VStack(alignment: .leading, spacing: 12) {
            if let item {
                drawerSection("清单内容") {
                    Text(item.text)
                        .font(.system(size: 13.5))
                        .lineSpacing(3)
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    AssigneeChip(assignee: item.assignee)
                    if let tid = item.ticketID {
                        Button {
                            onAfterNavigation?()
                            appModel.goToTicket(tid)
                        } label: {
                            Text("工单 #\(tid)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.horizontal, 7)
                                .frame(height: 22)
                                .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                        }
                        .buttonStyle(PaperPressButtonStyle())
                    }
                }
            } else if let who = node.assigneeLabel, !who.isEmpty {
                metaRow("执行者", who)
            }

            if !summaryText.isEmpty, summaryText != item?.text {
                drawerSection("执行摘要") {
                    PaperMarkdownView(
                        text: summaryText,
                        style: .compact,
                        foregroundOverride: Theme.textSecondary
                    )
                }
            }
        }
    }

    private var intentBody: some View {
        let ticket = node.ticketID.flatMap { view.ticket($0) }
        let detailText = nonEmpty(node.detail, fallback: node.summary)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                if let role = node.roleName, !role.isEmpty {
                    metaRow("角色", role)
                }
                if let tid = node.ticketID {
                    metaRow("工单", "#\(tid)", mono: true)
                }
                if let branch = node.branchName, !branch.isEmpty {
                    metaRow("分支", branch, mono: true)
                }
                if let ack = ticket?.ticket.ack, !ack.isEmpty {
                    metaRow("计划", ack)
                }
            }

            if let attention = ticket?.ticket.attention, !attention.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("等待你的回复")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.Status.attention)
                    PaperMarkdownView(text: attention, style: .compact)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.Status.attention.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.Status.attention.opacity(0.35), lineWidth: 1))
            }

            if !detailText.isEmpty {
                drawerSection("最新进展与回报") {
                    PaperMarkdownView(
                        text: detailText,
                        style: .compact,
                        foregroundOverride: Theme.textSecondary
                    )
                }
            }
        }
    }

    private var factBody: some View {
        let detailText = nonEmpty(node.detail, fallback: node.summary)
        return VStack(alignment: .leading, spacing: 12) {
            if let branch = node.branchName, !branch.isEmpty {
                metaRow("代码分支", branch, mono: true)
            }
            if let report = node.reportPath, !report.isEmpty {
                metaRow("报告文件", tilde(report), mono: true)
            }
            if !detailText.isEmpty {
                drawerSection("证据正文") {
                    PaperMarkdownView(text: detailText, style: .compact)
                }
            }
        }
    }

    private var findingBody: some View {
        let detailText = nonEmpty(node.detail, fallback: node.summary)
        return VStack(alignment: .leading, spacing: 12) {
            if !detailText.isEmpty {
                drawerSection("核心结论") {
                    PaperMarkdownView(text: detailText, style: .compact)
                }
            }
            if !node.deliverables.isEmpty {
                drawerSection("交付要点") {
                    PaperMarkdownView(
                        text: node.deliverables,
                        style: .compact,
                        foregroundOverride: Theme.textSecondary
                    )
                }
            }
            if !node.pitfalls.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Image(systemName: "lightbulb.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.Status.attention)
                        Text("避坑记录")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.Status.attention)
                    }
                    PaperMarkdownView(text: node.pitfalls, style: .compact)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.Status.attention.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.Status.attention.opacity(0.32), lineWidth: 1))
            }
            if !node.keyFiles.isEmpty {
                drawerSection("涉及文件") {
                    Text(node.keyFiles)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineSpacing(2.5)
                        .foregroundStyle(Theme.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var inheritedBody: some View {
        let detailText = nonEmpty(node.detail, fallback: node.summary)
        return VStack(alignment: .leading, spacing: 12) {
            if !detailText.isEmpty {
                drawerSection("关联说明与摘要") {
                    PaperMarkdownView(text: detailText, style: .compact)
                }
            }
            if !node.pitfalls.isEmpty {
                drawerSection("可复用避坑点") {
                    PaperMarkdownView(
                        text: node.pitfalls,
                        style: .compact,
                        foregroundOverride: Theme.textSecondary
                    )
                }
            }
        }
    }

    private var digestBody: some View {
        let members = resolvedDigestMembers
        return VStack(alignment: .leading, spacing: 12) {
            if !node.summary.isEmpty {
                PaperMarkdownView(
                    text: node.summary,
                    style: .compact,
                    foregroundOverride: Theme.textSecondary
                )
            }
            drawerSection("已折叠历史成员（\(members.count) 项）") {
                if members.isEmpty {
                    Text("暂无成员详情。")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                } else {
                    VStack(spacing: 6) {
                        ForEach(members) { member in
                            Button {
                                onSelectNode(member.id, true)
                            } label: {
                                HStack(alignment: .center, spacing: 8) {
                                    Image(systemName: ExplorationNodeVisual.symbol(for: member))
                                        .font(.system(size: 11))
                                        .foregroundStyle(member.tone.tint)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 5) {
                                            Text(member.badge)
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundStyle(Theme.textSecondary)
                                            if !member.subBadge.isEmpty {
                                                Text(member.subBadge)
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(Theme.textTertiary)
                                            }
                                        }
                                        Text(member.title)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundStyle(Theme.textPrimary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Theme.canvas, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
                                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.border, lineWidth: 1))
                            }
                            .buttonStyle(PaperPressButtonStyle())
                        }
                    }
                }
            }
        }
    }

    // MARK: - 底部就地动作（主按钮居右，无权限自动隐藏）

    private var hasFooterActions: Bool {
        switch node.kind {
        case .origin:
            return !nonEmpty(node.detail, fallback: node.summary).isEmpty
        case .goal:
            return editable && matchedItem != nil
        case .intent:
            return node.ticketID != nil
        case .fact:
            return (node.ticketID != nil && !(node.branchName ?? "").isEmpty)
                || !(node.reportPath ?? "").isEmpty
                || parentIntentID != nil
        case .finding:
            return node.knowledgeID != nil
        case .inherited:
            return node.relatedTaskID != nil || node.knowledgeID != nil || (editable && node.canUnlinkKnowledgeID != nil)
        case .digest:
            return true
        }
    }

    @ViewBuilder
    private var footerActions: some View {
        let sa = appModel.superagent
        switch node.kind {
        case .origin:
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button {
                    let text = nonEmpty(node.detail, fallback: node.summary)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) { copiedOrigin = true }
                    copyResetTask?.cancel()
                    copyResetTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        guard !Task.isCancelled else { return }
                        Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) { copiedOrigin = false }
                    }
                } label: {
                    Label(copiedOrigin ? "已复制原文" : "复制原文", systemImage: copiedOrigin ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }

        case .goal:
            if let item = matchedItem, editable {
                HStack(spacing: 8) {
                    Button("编辑摘要…") {
                        onEditItemSummary(item)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Spacer(minLength: 0)

                    if item.assignee == .unassigned {
                        Button("定谁来做…") {
                            onAssign()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    } else if item.assignee == .you {
                        Button(item.status == .done ? "标回待做" : "标为完成") {
                            Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                                sa.setItemDone(view.id, ord: item.ord, done: item.status != .done)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    }
                }
            }

        case .intent:
            if let tid = node.ticketID {
                let ticket = view.ticket(tid)
                let need = ticket?.stage.needsPerson
                HStack(spacing: 8) {
                    if let branch = node.branchName, !branch.isEmpty {
                        Button("看改动") {
                            onAfterNavigation?()
                            appModel.showTaskDiff(task: view.id, ticket: tid)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                    Spacer(minLength: 0)
                    switch need {
                    case .review:
                        Button("打回…") {
                            appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tid, kind: .reject)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        Button(sa.merging.contains(tid) ? "合并中…" : "通过") {
                            _ = sa.approve(tid)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(sa.merging.contains(tid))
                    case .answer:
                        Button("重试") { sa.retry(tid) }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                        Button("回答…") {
                            appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tid, kind: .answer)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    case .blocked, .stalled:
                        Button("重试") { sa.retry(tid) }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                        Button("补充…") {
                            appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tid, kind: .add)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    case .failed, .delivery:
                        Button("补充…") {
                            appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tid, kind: .add)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        Button("重试") { sa.retry(tid) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                    case nil:
                        Button("打开工单终端") {
                            onAfterNavigation?()
                            appModel.goToTicket(tid)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    }
                }
            }

        case .fact:
            HStack(spacing: 8) {
                if let parentID = parentIntentID {
                    Button("定位所属轮次") {
                        onSelectNode(parentID, false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
                Spacer(minLength: 0)
                if let tid = node.ticketID, let branch = node.branchName, !branch.isEmpty {
                    Button("查看代码改动") {
                        onAfterNavigation?()
                        appModel.showTaskDiff(task: view.id, ticket: tid)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                } else if let report = node.reportPath, !report.isEmpty {
                    Button("打开报告") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: report))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
            }

        case .finding:
            if let kid = node.knowledgeID {
                let entry = sa.knowledge.first(where: { $0.entry.id == kid })?.entry
                HStack(spacing: 8) {
                    if let entry {
                        Button(entry.pinned ? "取消置顶" : "置顶常驻") {
                            sa.setKnowledgePinned(kid, pinned: !entry.pinned)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                    Button("在知识库查看") {
                        onAfterNavigation?()
                        appModel.openKnowledgeBase(entryID: kid)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    Spacer(minLength: 0)
                    Button("接着做…") {
                        let ref: KnowledgeRef = entry?.taskID.map { .task($0) } ?? .knowledge(kid)
                        onAfterNavigation?()
                        appModel.startDerivedTask(scope: view.task.scope, ref: ref, refTitle: entry?.title ?? node.title)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
            }

        case .inherited:
            HStack(spacing: 8) {
                if editable, let unlinkID = node.canUnlinkKnowledgeID {
                    Button("解除关联") {
                        sa.removeTaskKnowledgeLink(view.id, knowledgeID: unlinkID)
                        onClose()
                    }
                    .buttonStyle(.bordered)
                    .foregroundStyle(Theme.Status.error)
                    .controlSize(.regular)
                }
                Spacer(minLength: 0)
                if let tid = node.relatedTaskID {
                    Button("打开 A-\(tid)") {
                        onAfterNavigation?()
                        appModel.openWorklist(task: tid)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                } else if let kid = node.knowledgeID {
                    Button("在知识库查看 K-\(kid)") {
                        onAfterNavigation?()
                        appModel.openKnowledgeBase(entryID: kid)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
            }

        case .digest:
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(isDigestExpanded ? "重新收起此组" : "在画布中展开此组") {
                    onToggleDigestExpansion(node.id)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }
        }
    }

    // MARK: - 辅助

    private var matchedItem: Item? {
        guard let ord = node.itemOrd else { return nil }
        return view.items.first { $0.ord == ord }
    }

    private var parentIntentID: String? {
        graph.edges.first(where: { $0.targetID == node.id && $0.relation == .yields })?.sourceID
    }

    private var resolvedDigestMembers: [ExplorationNode] {
        if let list = projected.coveredMembersByDigest[node.id], !list.isEmpty {
            return list.sorted { ($0.timestamp ?? 0) < ($1.timestamp ?? 0) }
        }
        let idSet = Set(node.coveredNodeIDs)
        return graph.nodes
            .filter { idSet.contains($0.id) }
            .sorted { ($0.timestamp ?? 0) < ($1.timestamp ?? 0) }
    }

    private func drawerSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(Theme.textTertiary)
            content()
        }
    }

    private func metaRow(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 54, alignment: .leading)
            Text(value)
                .font(mono ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private func nonEmpty(_ primary: String, fallback: String) -> String {
        let a = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !a.isEmpty { return a }
        return fallback.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    private static func formatTime(_ ts: Double) -> String {
        timeFmt.string(from: Date(timeIntervalSince1970: ts))
    }
}
