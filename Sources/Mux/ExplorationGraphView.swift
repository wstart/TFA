import AppKit
import SwiftUI
import SuperagentCore

// MARK: - 7 类语义节点的纸面视觉映射（严格遵循 DESIGN.md 与 #74 规范，零阴影零霓虹）

enum ExplorationNodeVisual {
    static func symbol(for node: ExplorationNode) -> String {
        switch node.kind {
        case .origin:
            return "flag"
        case .goal:
            if node.itemDone == true { return "checkmark.circle.fill" }
            if node.tone == .attention || node.tone == .error { return "hand.raised" }
            if node.isRunning || node.tone == .active { return "circle.lefthalf.filled" }
            return "circle"
        case .intent:
            if node.subBadge.contains("评审") || node.roleName == "评审" { return "magnifyingglass" }
            if node.subBadge.contains("打回") || node.subBadge.contains("重做") { return "arrow.uturn.backward" }
            return "hammer"
        case .fact:
            if !(node.branchName ?? "").isEmpty || node.subBadge.contains("代码") || node.subBadge.contains("分支") {
                return "arrow.triangle.branch"
            }
            if node.subBadge.contains("留言") || node.subBadge.contains("提问") {
                return "bubble.left"
            }
            return "doc.text"
        case .finding:
            return node.knowledgeID != nil ? "sparkles" : "checkmark.seal.fill"
        case .inherited:
            if node.subBadge.contains("退回") { return "arrow.uturn.backward" }
            if node.subBadge.contains("经验") || node.knowledgeID != nil { return "sparkles" }
            return "arrow.turn.down.right"
        case .digest:
            return "square.stack.3d.up"
        }
    }

    static func badgeForeground(for node: ExplorationNode) -> Color {
        switch node.kind {
        case .origin:
            return Theme.textPrimary
        case .goal:
            if node.itemDone == true { return Theme.Status.positive }
            if node.tone == .attention { return Theme.Status.attention }
            return Theme.textSecondary
        case .intent:
            if node.tone == .attention { return Theme.Status.attention }
            if node.tone == .error { return Theme.Status.error }
            return node.isRunning ? Theme.textPrimary : Theme.textSecondary
        case .fact:
            return node.tone == .attention ? Theme.Status.attention : Theme.textSecondary
        case .finding:
            return Theme.Status.positive
        case .inherited:
            return Theme.textPrimary
        case .digest:
            return Theme.textSecondary
        }
    }

    static func badgeBackground(for node: ExplorationNode) -> Color {
        switch node.kind {
        case .finding:
            return Theme.Status.positive.opacity(0.14)
        case .inherited:
            return Theme.accent.opacity(0.32)
        case .intent where node.tone == .attention:
            return Theme.Status.attention.opacity(0.14)
        case .intent where node.tone == .error:
            return Theme.Status.error.opacity(0.14)
        case .goal where node.tone == .attention:
            return Theme.Status.attention.opacity(0.14)
        default:
            return Theme.surface2
        }
    }

    static func cardBackground(for node: ExplorationNode) -> Color {
        switch node.kind {
        case .origin:
            return Theme.chrome
        case .goal:
            return node.tone == .attention ? Theme.Status.attention.opacity(0.07) : Theme.surface
        case .intent:
            if node.tone == .attention { return Theme.Status.attention.opacity(0.08) }
            if node.tone == .error { return Theme.Status.error.opacity(0.07) }
            return node.isRunning ? Theme.surface : Theme.chrome
        case .fact:
            return Theme.canvas
        case .finding:
            return node.knowledgeID != nil ? Theme.Status.positive.opacity(0.06) : Theme.surface
        case .inherited:
            return Theme.accent.opacity(0.16)
        case .digest:
            return Theme.surface2
        }
    }

    static func leftRailColor(for node: ExplorationNode) -> Color? {
        switch node.kind {
        case .origin:
            return Theme.brand
        case .goal:
            if node.itemDone == true { return Theme.Status.positive }
            if node.tone == .attention { return Theme.Status.attention }
            return nil
        case .intent:
            return nil
        case .fact:
            return node.tone == .attention ? Theme.Status.attention : Theme.textSecondary
        case .finding:
            return Theme.Status.positive
        case .inherited:
            return Theme.accent
        case .digest:
            return nil
        }
    }

    static func leftRailWidth(for node: ExplorationNode) -> CGFloat {
        switch node.kind {
        case .finding, .inherited: return 3.5
        case .origin, .goal: return 3.0
        case .fact: return node.tone == .attention ? 3.0 : 2.5
        default: return 0
        }
    }

    static func miniMapColor(for node: ExplorationNode) -> Color {
        if node.isRunning || node.kind == .origin { return Theme.brand }
        if node.tone == .attention || node.tone == .error { return Theme.Status.attention }
        if node.kind == .finding || node.itemDone == true { return Theme.Status.positive }
        return Theme.Colors.mist
    }
}

// MARK: - 探索图谱实例缓存与 120Hz 布局投影记忆化缓存（R1-10）

@MainActor
enum TaskExplorationGraphCache {
    struct Key: Hashable {
        let runtimeID: ObjectIdentifier
        let engineID: ObjectIdentifier?
        let taskID: Int64
        let taskUpdatedAt: Double
        let taskStage: String
        let taskStatus: String
        let itemCount: Int
        let ticketCount: Int
        let allTasksStamp: Int
        let knowledgeStamp: Int
    }

    private struct Entry {
        let key: Key
        let taskView: TaskView
        let graph: TaskExplorationGraph?
    }

    static let maxEntries = 16
    private static var entries: [Key: Entry] = [:]
    private static var order: [Key] = []
    private(set) static var hitCount: Int = 0
    private(set) static var missCount: Int = 0

    static func clearCache() {
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        hitCount = 0
        missCount = 0
    }

    static func resolve(for view: TaskView, runtime sa: SuperagentRuntime) -> TaskExplorationGraph? {
        // 显式读取 tasks 与 knowledge 以保持 @Observable 追踪，同时构建轻量内存指纹
        var tasksHasher = Hasher()
        tasksHasher.combine(sa.tasks.count)
        for t in sa.tasks {
            tasksHasher.combine(t.id)
            tasksHasher.combine(t.task.updatedAt)
            tasksHasher.combine(t.task.status.rawValue)
            tasksHasher.combine(t.task.stage)
            tasksHasher.combine(t.doneCount)
            tasksHasher.combine(t.totalCount)
            tasksHasher.combine(t.tickets.count)
        }

        var kbHasher = Hasher()
        kbHasher.combine(sa.knowledge.count)
        for k in sa.knowledge {
            kbHasher.combine(k.id)
            kbHasher.combine(k.entry.updatedAt)
            kbHasher.combine(k.entry.pinned)
            kbHasher.combine(k.entry.archived)
            kbHasher.combine(k.entry.tldr)
        }

        guard sa.engine != nil else { return nil }

        let key = Key(
            runtimeID: ObjectIdentifier(sa),
            engineID: sa.engine.map(ObjectIdentifier.init),
            taskID: view.id,
            taskUpdatedAt: view.task.updatedAt,
            taskStage: view.task.stage,
            taskStatus: view.task.status.rawValue,
            itemCount: view.items.count,
            ticketCount: view.tickets.count,
            allTasksStamp: tasksHasher.finalize(),
            knowledgeStamp: kbHasher.finalize()
        )

        if let cached = entries[key], cached.taskView == view {
            hitCount &+= 1
            if order.last != key, let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
                order.append(key)
            }
            return cached.graph
        }

        missCount &+= 1
        let computed = sa.taskExplorationGraph(view.id)
        if entries[key] == nil, order.count >= maxEntries, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        entries[key] = Entry(key: key, taskView: view, graph: computed)
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
        return computed
    }
}

@MainActor
enum ExplorationGraphProjectionCache {
    struct LayoutCacheKey: Hashable {
        let focusTaskID: Int64
        let signature: String
        let nodeCount: Int
        let edgeCount: Int
        let expandAllColdDigests: Bool
        let expandedDigestIDs: Set<String>
    }

    private struct Entry {
        let key: LayoutCacheKey
        let sourceGraph: TaskExplorationGraph
        let projected: TaskExplorationGraphLayout.ProjectedGraph
    }

    static let maxEntries = 16
    private static var entries: [LayoutCacheKey: Entry] = [:]
    private static var order: [LayoutCacheKey] = []
    private(set) static var hitCount: Int = 0
    private(set) static var missCount: Int = 0

    static func clearCache() {
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        hitCount = 0
        missCount = 0
    }

    static func project(
        _ graph: TaskExplorationGraph,
        expandAllColdDigests: Bool = false,
        expandedDigestIDs: Set<String> = []
    ) -> TaskExplorationGraphLayout.ProjectedGraph {
        let normalizedExpanded: Set<String> = expandAllColdDigests ? [] : expandedDigestIDs
        let key = LayoutCacheKey(
            focusTaskID: graph.focusTaskID,
            signature: graph.signature,
            nodeCount: graph.nodes.count,
            edgeCount: graph.edges.count,
            expandAllColdDigests: expandAllColdDigests,
            expandedDigestIDs: normalizedExpanded
        )

        if let cached = entries[key], cached.sourceGraph == graph {
            hitCount &+= 1
            if order.last != key, let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
                order.append(key)
            }
            return cached.projected
        }

        missCount &+= 1
        let effectiveGraph: TaskExplorationGraph
        if !expandAllColdDigests && !normalizedExpanded.isEmpty {
            var filtered = graph
            filtered.nodes.removeAll { $0.kind == .digest && normalizedExpanded.contains($0.id) }
            filtered.edges.removeAll { $0.relation == .covers && normalizedExpanded.contains($0.sourceID) }
            effectiveGraph = filtered
        } else {
            effectiveGraph = graph
        }

        let projected = TaskExplorationGraphLayout.project(
            effectiveGraph,
            expandColdDigests: expandAllColdDigests
        )

        if entries[key] == nil, order.count >= maxEntries, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        entries[key] = Entry(key: key, sourceGraph: graph, projected: projected)
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
        return projected
    }
}

// MARK: - 任务详情页「探索图谱」卡片（渐进披露 + 内嵌 400pt 画布 + 全屏画布）

struct TaskExplorationGraphCard: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let view: TaskView
    let editable: Bool
    let assign: () -> Void
    /// 在任务卡内嵌场景启用智能默认折叠（简单单工单线性任务收成 1 行纸面条）；独立挂载沿用 `graph.shouldDefaultExpand`。
    var smartDefaultCollapse: Bool = false
    /// 测试或调用方可显式覆盖默认展开态；用户点击展开/收起后的 `manualExpandOverride` 优先级更高。
    var initialExpandedOverride: Bool? = nil

    @State private var manualExpandOverride: [Int64: Bool] = [:]
    @State private var showFullscreen = false
    @State private var showLinkPicker = false
    @State private var editingSummaryItem: Item?
    @State private var expandAllColdDigests = false
    @State private var expandedDigestIDs: Set<String> = []
    @State private var nodeOverrides: [String: CGPoint] = [:]
    @State private var resetLayoutToken: Int = 0
    @State private var fitViewToken: Int = 0

    /// 智能默认展开判断：仅当任务具备值得立刻检视的拓扑结构（多工单 / 退回 / 链接项 / 前置依赖 / 冷分支摘要 / 节点数 > 5）时默认展开，
    /// 避免简单单工单线性任务的 416pt 画布挤占清单与 Diff。
    static func shouldExpandByDefault(graph: TaskExplorationGraph, view: TaskView) -> Bool {
        view.tickets.count > 1
            || !view.handbacks.isEmpty
            || !view.linked.isEmpty
            || !view.task.deps.isEmpty
            || graph.coldDigestCount > 0
            || graph.nodes.contains(where: { $0.kind == .digest })
            || graph.nodes.count > 5
    }

    static func resolveExpanded(
        userToggle: Bool?,
        initialOverride: Bool?,
        smartDefaultCollapse: Bool,
        graph: TaskExplorationGraph,
        view: TaskView
    ) -> Bool {
        if let userToggle { return userToggle }
        if let initialOverride { return initialOverride }
        if smartDefaultCollapse {
            return shouldExpandByDefault(graph: graph, view: view)
        }
        return graph.shouldDefaultExpand
    }

    static func compactBarTitle(graph: TaskExplorationGraph) -> String {
        let nodeCount = graph.nodes.filter { $0.kind != .digest }.count
        return nodeCount > 0 ? "探索图谱 · \(nodeCount) 个节点" : "探索图谱 · 暂无节点"
    }

    var body: some View {
        let sa = appModel.superagent
        if let graph = TaskExplorationGraphCache.resolve(for: view, runtime: sa) {
            let expanded = Self.resolveExpanded(
                userToggle: manualExpandOverride[view.id],
                initialOverride: initialExpandedOverride,
                smartDefaultCollapse: smartDefaultCollapse,
                graph: graph,
                view: view
            )
            Group {
                if !expanded {
                    compactBar(graph: graph)
                } else {
                    expandedCard(graph: graph)
                }
            }
            .onChange(of: view.id) { _, _ in
                expandAllColdDigests = false
                expandedDigestIDs.removeAll()
                nodeOverrides.removeAll()
                showFullscreen = false
            }
            .sheet(isPresented: $showFullscreen) {
                fullscreenSheet(graph: graph)
                    .environment(appModel)
            }
            .sheet(item: $editingSummaryItem) { item in
                ItemSummarySheet(taskID: view.id, item: item)
                    .environment(appModel)
            }
        }
    }

    // MARK: - 渐进披露：44pt 纸面单行条

    private func compactBar(graph: TaskExplorationGraph) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.textSecondary)

            Text(Self.compactBarTitle(graph: graph))
                .font(.system(size: 12.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            if editable {
                manageLinksButton
            }

            Button {
                Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                    manualExpandOverride[view.id] = true
                }
            } label: {
                HStack(spacing: 4) {
                    Text("展开")
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
            }
            .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 6))
            .help("展开实时因果探索图谱画布")
            .accessibilityLabel("展开探索图谱")
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(Theme.border, lineWidth: 1))
    }

    // MARK: - 默认展开内嵌画布卡

    private func expandedCard(graph: TaskExplorationGraph) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar(graph: graph, isFullscreen: false)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)

            Hairline()

            ExplorationGraphWorkspace(
                view: view,
                graph: graph,
                editable: editable,
                isFullscreen: false,
                expandAllColdDigests: $expandAllColdDigests,
                expandedDigestIDs: $expandedDigestIDs,
                nodeOverrides: $nodeOverrides,
                fitViewToken: fitViewToken,
                resetLayoutToken: resetLayoutToken,
                onAssign: assign,
                onEditItemSummary: { editingSummaryItem = $0 },
                onRequestCloseFullscreen: nil
            )
            .frame(maxWidth: .infinity)
            .frame(height: 416)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
        .saCard(padding: 0)
    }

    // MARK: - 全屏画布弹窗

    private func fullscreenSheet(graph: TaskExplorationGraph) -> some View {
        VStack(spacing: 0) {
            headerBar(graph: graph, isFullscreen: true)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(Theme.surface)

            Hairline()

            ExplorationGraphWorkspace(
                view: view,
                graph: graph,
                editable: editable,
                isFullscreen: true,
                expandAllColdDigests: $expandAllColdDigests,
                expandedDigestIDs: $expandedDigestIDs,
                nodeOverrides: $nodeOverrides,
                fitViewToken: fitViewToken,
                resetLayoutToken: resetLayoutToken,
                onAssign: {
                    showFullscreen = false
                    assign()
                },
                onEditItemSummary: { item in
                    editingSummaryItem = item
                },
                onRequestCloseFullscreen: {
                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                        showFullscreen = false
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 1040, idealWidth: 1220, minHeight: 680, idealHeight: 780)
        .background(Theme.canvas)
    }

    // MARK: - 顶栏工具条

    private func headerBar(graph: TaskExplorationGraph, isFullscreen: Bool) -> some View {
        let allDigestIDs = graph.nodes.filter { $0.kind == .digest }.map(\.id)
        let remainingFolded = expandAllColdDigests
            ? 0
            : allDigestIDs.filter { !expandedDigestIDs.contains($0) }.count
        let allColdExpanded = expandAllColdDigests || (!allDigestIDs.isEmpty && remainingFolded == 0)

        return HStack(alignment: .center, spacing: 8) {
            SectionLabel(title: isFullscreen ? "探索图谱 · \(view.task.label) \(view.task.title)" : "探索图谱")
                .lineLimit(1)

            if !graph.statsText.isEmpty {
                ViewThatFits(in: .horizontal) {
                    Text(graph.statsText)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 5))
                    EmptyView()
                }
            }

            Spacer(minLength: 8)

            if graph.coldDigestCount > 0 || !allDigestIDs.isEmpty {
                Button(allColdExpanded ? "收起冷分支" : "展开冷分支 (\(remainingFolded > 0 ? remainingFolded : graph.coldDigestCount))") {
                    Theme.Motion.run(Theme.Motion.layout, reduceMotion: reduceMotion) {
                        if allColdExpanded {
                            expandAllColdDigests = false
                            expandedDigestIDs.removeAll()
                        } else {
                            expandedDigestIDs.removeAll()
                            expandAllColdDigests = true
                        }
                        fitViewToken += 1
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(allColdExpanded ? "重新折叠已完结的历史冷分支" : "展开画布中被折叠的历史执行分支")
            }

            if editable && !isFullscreen {
                manageLinksButton
            }

            if !isFullscreen {
                Button("收起") {
                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                        manualExpandOverride[view.id] = false
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("收起探索图谱画布为单行条")
            }

            if isFullscreen {
                Button {
                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                        showFullscreen = false
                    }
                } label: {
                    Label("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button {
                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                        showFullscreen = true
                    }
                } label: {
                    Label("全屏画布", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("在全屏画布中沉浸浏览与操作探索图谱")
            }
        }
    }

    private var manageLinksButton: some View {
        let sa = appModel.superagent
        return Button("管理关联…") {
            showLinkPicker = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help("添加或移除关联的历史已完成任务总结与经验卡片")
        .popover(isPresented: $showLinkPicker, arrowEdge: .bottom) {
            KnowledgeLinkPicker(
                currentTaskID: view.id,
                preferredScope: view.task.scope,
                selectedIDs: Binding(
                    get: { Set(view.relatedKnowledge.map(\.knowledgeID)) },
                    set: { sa.setTaskKnowledgeLinks(view.id, knowledgeIDs: Array($0).sorted()) }
                ),
                onOpenTask: { tid in
                    showLinkPicker = false
                    appModel.openWorklist(task: tid)
                }
            )
            .environment(appModel)
        }
    }
}

// MARK: - 交互式画布工作区（平移/缩放/拖拽锁坐标/流动边/MiniMap/右侧抽屉）

private struct ExplorationGraphWorkspace: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let view: TaskView
    let graph: TaskExplorationGraph
    let editable: Bool
    let isFullscreen: Bool
    @Binding var expandAllColdDigests: Bool
    @Binding var expandedDigestIDs: Set<String>
    @Binding var nodeOverrides: [String: CGPoint]
    let fitViewToken: Int
    let resetLayoutToken: Int
    let onAssign: () -> Void
    let onEditItemSummary: (Item) -> Void
    let onRequestCloseFullscreen: (() -> Void)?

    @State private var scale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var panStartOffset: CGSize? = nil
    @State private var pinchStartScale: CGFloat? = nil
    @State private var viewportSize: CGSize = CGSize(width: 820, height: 400)
    @State private var draggingNodeID: String? = nil
    @State private var dragStartOrigin: CGPoint? = nil
    @State private var hoveredNodeID: String? = nil
    @State private var selectedNodeID: String? = nil
    @State private var digestBackStack: [String] = []
    @State private var didInitialFit = false
    @State private var userMovedViewport = false
    @State private var appActive = NSApp.isActive

    private static let minScale: CGFloat = 0.35
    private static let maxScale: CGFloat = 1.65

    var body: some View {
        let projected = ExplorationGraphProjectionCache.project(
            graph,
            expandAllColdDigests: expandAllColdDigests,
            expandedDigestIDs: expandedDigestIDs
        )
        let activeHoverID = draggingNodeID == nil ? hoveredNodeID : nil
        let connectedIDs = Self.connectedNodeIDs(for: activeHoverID, in: projected.edges)
        let selectedNode = selectedNodeID.flatMap { id in
            projected.nodes.first(where: { $0.id == id })?.node
                ?? graph.nodes.first(where: { $0.id == id })
        }
        let hasRunningEdges = projected.edges.contains { $0.edge.isRunning }
        let animateFlow = hasRunningEdges && !reduceMotion && appActive
        let bounds = effectiveGraphBounds(projected: projected)
        let worldSize = CGSize(
            width: max(projected.canvasSize.width, bounds.maxX + 80),
            height: max(projected.canvasSize.height, bounds.maxY + 80)
        )
        let showMiniMap = shouldShowMiniMap(projected: projected, bounds: bounds)

        ZStack(alignment: .trailing) {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    dotGridBackground

                    // 可平移/缩放的世界坐标容器：置于 GeometryReader 内，绝不向父层 TaskCard 撑大 minWidth
                    ZStack(alignment: .topLeading) {
                        edgesLayer(
                            projected: projected,
                            animateFlow: animateFlow,
                            activeHoverID: activeHoverID,
                            worldSize: worldSize
                        )
                        nodesLayer(
                            projected: projected,
                            activeHoverID: activeHoverID,
                            connectedIDs: connectedIDs,
                            worldSize: worldSize
                        )
                    }
                    .frame(width: worldSize.width, height: worldSize.height, alignment: .topLeading)
                    .scaleEffect(scale, anchor: .topLeading)
                    .offset(offset)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture {
                    if selectedNodeID != nil {
                        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                            selectedNodeID = nil
                            digestBackStack.removeAll()
                        }
                    }
                }
                .gesture(canvasPanGesture)
                .gesture(canvasMagnifyGesture)
                .overlay(alignment: .bottomLeading) {
                    zoomToolbar(projected: projected)
                        .padding(12)
                }
                .overlay(alignment: .bottomTrailing) {
                    if showMiniMap {
                        miniMap(projected: projected, bounds: bounds)
                            .padding(12)
                            .padding(.trailing, selectedNode != nil ? 364 : 0)
                            .animation(Theme.Motion.value(Theme.Motion.panel, reduceMotion: reduceMotion), value: selectedNode != nil)
                    }
                }
                .onAppear {
                    guard geo.size.width > 80, geo.size.height > 80 else { return }
                    viewportSize = geo.size
                    if !didInitialFit {
                        didInitialFit = true
                        fitView(projected: projected, in: geo.size, animated: false)
                    }
                }
                .onChange(of: geo.size) { _, newSize in
                    guard newSize.width > 80, newSize.height > 80 else { return }
                    let widthChanged = abs(newSize.width - viewportSize.width) > 1
                    viewportSize = newSize
                    if !didInitialFit {
                        didInitialFit = true
                        fitView(projected: projected, in: newSize, animated: false)
                    } else if widthChanged && !userMovedViewport {
                        fitView(projected: projected, in: newSize, animated: false)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .clipped()

            if let selectedNode {
                ExplorationNodeDrawer(
                    view: view,
                    graph: graph,
                    projected: projected,
                    node: selectedNode,
                    editable: editable,
                    isDigestExpanded: expandAllColdDigests || expandedDigestIDs.contains(selectedNode.id),
                    digestBackStack: digestBackStack,
                    onClose: {
                        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                            selectedNodeID = nil
                            digestBackStack.removeAll()
                        }
                    },
                    onSelectNode: { nextID, pushBack in
                        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                            if pushBack, let cur = selectedNodeID {
                                digestBackStack.append(cur)
                            } else if !pushBack {
                                digestBackStack.removeAll()
                            }
                            selectedNodeID = nextID
                        }
                    },
                    onNavigateBackDigest: {
                        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                            if let prev = digestBackStack.popLast() {
                                selectedNodeID = prev
                            }
                        }
                    },
                    onToggleDigestExpansion: { digestID in
                        var nextExpandAll = expandAllColdDigests
                        var nextSet = expandedDigestIDs
                        if nextExpandAll {
                            let allIDs = Set(graph.nodes.filter { $0.kind == .digest }.map(\.id))
                            nextExpandAll = false
                            nextSet = allIDs.subtracting([digestID])
                        } else if nextSet.contains(digestID) {
                            nextSet.remove(digestID)
                        } else {
                            nextSet.insert(digestID)
                        }
                        Theme.Motion.run(Theme.Motion.layout, reduceMotion: reduceMotion) {
                            expandAllColdDigests = nextExpandAll
                            expandedDigestIDs = nextSet
                            userMovedViewport = false
                        }
                        DispatchQueue.main.async {
                            let updatedProjected = ExplorationGraphProjectionCache.project(
                                graph,
                                expandAllColdDigests: expandAllColdDigests,
                                expandedDigestIDs: expandedDigestIDs
                            )
                            fitView(projected: updatedProjected, animated: true)
                        }
                    },
                    onAssign: onAssign,
                    onEditItemSummary: onEditItemSummary,
                    onAfterNavigation: onRequestCloseFullscreen
                )
                .transition(Theme.Motion.reveal(edge: .trailing, reduceMotion: reduceMotion))
                .zIndex(20)
            }
        }
        .background(Theme.chrome.opacity(0.45))
        .onExitCommand {
            if selectedNodeID != nil {
                Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                    selectedNodeID = nil
                    digestBackStack.removeAll()
                }
            } else if isFullscreen {
                onRequestCloseFullscreen?()
            }
        }
        .onChange(of: fitViewToken) { _, _ in
            userMovedViewport = false
            fitView(projected: projected, animated: true)
        }
        .onChange(of: resetLayoutToken) { _, _ in
            userMovedViewport = false
            Theme.Motion.run(Theme.Motion.layout, reduceMotion: reduceMotion) {
                nodeOverrides.removeAll()
                fitView(projected: projected, animated: true)
            }
        }
        .onChange(of: view.id) { _, _ in
            didInitialFit = false
            userMovedViewport = false
            selectedNodeID = nil
            digestBackStack.removeAll()
            hoveredNodeID = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            appActive = false
        }
    }

    // MARK: - 坐标计算（用户拖拽锁死 prevPos）

    private func effectiveFrame(for positioned: TaskExplorationGraphLayout.PositionedNode) -> CGRect {
        if let origin = nodeOverrides[positioned.id] {
            return CGRect(origin: origin, size: positioned.frame.size)
        }
        return positioned.frame
    }

    private func effectiveGraphBounds(projected: TaskExplorationGraphLayout.ProjectedGraph) -> CGRect {
        guard !projected.nodes.isEmpty else {
            return CGRect(origin: .zero, size: maxSize(projected.canvasSize, CGSize(width: 280, height: 140)))
        }
        var rect = effectiveFrame(for: projected.nodes[0])
        for n in projected.nodes.dropFirst() {
            rect = rect.union(effectiveFrame(for: n))
        }
        return rect.insetBy(dx: -24, dy: -24)
    }

    private func maxSize(_ a: CGSize, _ b: CGSize) -> CGSize {
        CGSize(width: max(a.width, b.width), height: max(a.height, b.height))
    }

    private func fitView(projected: TaskExplorationGraphLayout.ProjectedGraph, in explicitSize: CGSize? = nil, animated: Bool) {
        let vp = explicitSize ?? viewportSize
        let bounds = effectiveGraphBounds(projected: projected)
        guard bounds.width > 1, bounds.height > 1, vp.width > 40, vp.height > 40 else { return }
        let leftInset: CGFloat = 16
        let rightInset: CGFloat = selectedNodeID != nil ? 372 : 16
        let topInset: CGFloat = 14
        let bottomInset: CGFloat = 52
        let usableWidth = max(120, vp.width - leftInset - rightInset)
        let usableHeight = max(120, vp.height - topInset - bottomInset)
        let rawScale = min(usableWidth / bounds.width, usableHeight / bounds.height)
        let targetScale = min(1.0, max(Self.minScale, rawScale))
        let targetOffset = CGSize(
            width: leftInset + (usableWidth - bounds.width * targetScale) * 0.5 - bounds.minX * targetScale,
            height: topInset + (usableHeight - bounds.height * targetScale) * 0.5 - bounds.minY * targetScale
        )
        if animated {
            Theme.Motion.run(Theme.Motion.layout, reduceMotion: reduceMotion) {
                scale = targetScale
                offset = targetOffset
            }
        } else {
            scale = targetScale
            offset = targetOffset
        }
    }

    private func zoom(by factor: CGFloat) {
        userMovedViewport = true
        let clamped = min(Self.maxScale, max(Self.minScale, scale * factor))
        let center = CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)
        let worldX = (center.x - offset.width) / scale
        let worldY = (center.y - offset.height) / scale
        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
            scale = clamped
            offset = CGSize(
                width: center.x - worldX * clamped,
                height: center.y - worldY * clamped
            )
        }
    }

    // MARK: - 0ms 跟手画布平移与捏合缩放手势

    private var canvasPanGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                guard draggingNodeID == nil else { return }
                userMovedViewport = true
                if panStartOffset == nil { panStartOffset = offset }
                let start = panStartOffset ?? offset
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    offset = CGSize(
                        width: start.width + value.translation.width,
                        height: start.height + value.translation.height
                    )
                }
            }
            .onEnded { _ in
                panStartOffset = nil
            }
    }

    private var canvasMagnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                userMovedViewport = true
                if pinchStartScale == nil { pinchStartScale = scale }
                let base = pinchStartScale ?? scale
                let next = min(Self.maxScale, max(Self.minScale, base * value.magnification))
                let center = CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)
                let worldX = (center.x - offset.width) / scale
                let worldY = (center.y - offset.height) / scale
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    scale = next
                    offset = CGSize(
                        width: center.x - worldX * next,
                        height: center.y - worldY * next
                    )
                }
            }
            .onEnded { _ in
                pinchStartScale = nil
            }
    }

    // MARK: - 点阵背景

    private var dotGridBackground: some View {
        Canvas { context, size in
            let spacing: CGFloat = 22
            let radius: CGFloat = 0.8
            let diameter = radius * 2
            var dots = Path()
            var y: CGFloat = 12
            while y < size.height {
                var x: CGFloat = 12
                while x < size.width {
                    dots.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: diameter, height: diameter))
                    x += spacing
                }
                y += spacing
            }
            context.fill(dots, with: .color(Theme.borderStrong.opacity(0.28)))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - 5 类有向因果边渲染（无运行中边时彻底卸载 TimelineView，待机 0% CPU）

    @ViewBuilder
    private func edgesLayer(
        projected: TaskExplorationGraphLayout.ProjectedGraph,
        animateFlow: Bool,
        activeHoverID: String?,
        worldSize: CGSize
    ) -> some View {
        let frames = Dictionary(uniqueKeysWithValues: projected.nodes.map { ($0.id, effectiveFrame(for: $0)) })
        let nodesByID = Dictionary(uniqueKeysWithValues: projected.nodes.map { ($0.id, $0.node) })

        if animateFlow {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                let phase = -CGFloat((t.truncatingRemainder(dividingBy: 1.4)) / 1.4) * 10.0
                edgesCanvasPair(
                    edges: projected.edges,
                    frames: frames,
                    nodesByID: nodesByID,
                    activeHoverID: activeHoverID,
                    dashPhase: phase,
                    size: worldSize
                )
            }
        } else {
            edgesCanvasPair(
                edges: projected.edges,
                frames: frames,
                nodesByID: nodesByID,
                activeHoverID: activeHoverID,
                dashPhase: 0,
                size: worldSize
            )
        }
    }

    private func edgesCanvasPair(
        edges: [TaskExplorationGraphLayout.RoutedEdge],
        frames: [String: CGRect],
        nodesByID: [String: ExplorationNode],
        activeHoverID: String?,
        dashPhase: CGFloat,
        size: CGSize
    ) -> some View {
        let highlightedEdges = activeHoverID.map { hid in
            edges.filter { $0.edge.sourceID == hid || $0.edge.targetID == hid }
        } ?? []

        return ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                for routed in edges {
                    Self.drawEdge(
                        routed.edge,
                        frames: frames,
                        nodesByID: nodesByID,
                        highlighted: false,
                        dashPhase: dashPhase,
                        in: &context
                    )
                }
            }
            .opacity(activeHoverID == nil ? 1.0 : 0.18)
            .animation(Theme.Motion.value(Theme.Motion.snap, reduceMotion: reduceMotion), value: activeHoverID != nil)

            if !highlightedEdges.isEmpty {
                Canvas { context, _ in
                    for routed in highlightedEdges {
                        Self.drawEdge(
                            routed.edge,
                            frames: frames,
                            nodesByID: nodesByID,
                            highlighted: true,
                            dashPhase: dashPhase,
                            in: &context
                        )
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func drawEdge(
        _ edge: ExplorationEdge,
        frames: [String: CGRect],
        nodesByID: [String: ExplorationNode],
        highlighted: Bool,
        dashPhase: CGFloat,
        in context: inout GraphicsContext
    ) {
        guard let src = frames[edge.sourceID], let dst = frames[edge.targetID] else { return }

        let start = CGPoint(x: src.maxX, y: src.midY)
        let end = CGPoint(x: dst.minX, y: dst.midY)
        let dx = abs(end.x - start.x)
        let handleOffset = max(38, min(140, dx * 0.45))
        let c1 = CGPoint(x: start.x + handleOffset, y: start.y)
        let c2 = CGPoint(x: end.x - handleOffset, y: end.y)

        let targetNode = nodesByID[edge.targetID]
        let strokeColor: Color
        let lineWidth: CGFloat
        var dash: [CGFloat] = []

        if highlighted {
            strokeColor = edge.relation == .proves ? Theme.Status.positive : Theme.brand
            lineWidth = 2.0
            if edge.isRunning { dash = [6, 4] }
            else if edge.relation == .derivedFrom { dash = [5, 3.5] }
            else if edge.relation == .covers { dash = [2, 3] }
        } else {
            switch edge.relation {
            case .spawns:
                if edge.isRunning {
                    strokeColor = Theme.brand
                    lineWidth = 1.8
                    dash = [6, 4]
                } else {
                    strokeColor = Theme.borderStrong
                    lineWidth = 1.5
                }
            case .derivedFrom:
                strokeColor = edge.isRework
                    ? Theme.Status.attention
                    : (edge.isCrossTask ? Theme.accent : Theme.textSecondary)
                lineWidth = 1.4
                dash = [5, 3.5]
            case .yields:
                let attentionTarget = targetNode?.tone == .attention || targetNode?.tone == .error
                strokeColor = attentionTarget ? Theme.Status.attention : Theme.borderStrong
                lineWidth = attentionTarget ? 1.5 : 1.35
            case .proves:
                strokeColor = Theme.Status.positive
                lineWidth = 1.75
            case .covers:
                strokeColor = Theme.Colors.pewter.opacity(0.65)
                lineWidth = 1.0
                dash = [2, 3]
            }
        }

        let style = StrokeStyle(
            lineWidth: lineWidth,
            lineCap: .round,
            dash: dash,
            dashPhase: edge.isRunning ? dashPhase : 0
        )

        var curve = Path()
        curve.move(to: start)
        curve.addCurve(to: end, control1: c1, control2: c2)
        context.stroke(curve, with: .color(strokeColor), style: style)

        // 起点 4.5pt 实心圆点
        let startDot = CGRect(x: start.x - 2.25, y: start.y - 2.25, width: 4.5, height: 4.5)
        context.fill(Path(ellipseIn: startDot), with: .color(strokeColor))

        // 终点 5pt 切线微箭头
        let tdx = end.x - c2.x
        let tdy = end.y - c2.y
        let angle = hypot(tdx, tdy) > 0.5 ? atan2(tdy, tdx) : 0
        let wing: CGFloat = 5.0
        let spread: CGFloat = 0.50
        let p1 = CGPoint(x: end.x - wing * cos(angle - spread), y: end.y - wing * sin(angle - spread))
        let p2 = CGPoint(x: end.x - wing * cos(angle + spread), y: end.y - wing * sin(angle + spread))
        var arrow = Path()
        arrow.move(to: p1)
        arrow.addLine(to: end)
        arrow.addLine(to: p2)
        context.stroke(
            arrow,
            with: .color(strokeColor),
            style: StrokeStyle(lineWidth: max(1.4, lineWidth), lineCap: .round, lineJoin: .round)
        )

        // 打回 / 语义中点微标签
        if !edge.label.isEmpty || edge.isRework {
            let labelText = edge.label.isEmpty ? "打回" : edge.label
            let mid = cubicMidpoint(start: start, c1: c1, c2: c2, end: end)
            let resolved = context.resolve(
                Text(labelText)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(edge.isRework ? Theme.Status.attention : Theme.textSecondary)
            )
            let textSize = resolved.measure(in: CGSize(width: 100, height: 24))
            let bgRect = CGRect(
                x: mid.x - textSize.width * 0.5 - 5,
                y: mid.y - textSize.height * 0.5 - 2,
                width: textSize.width + 10,
                height: textSize.height + 4
            )
            let pill = Path(roundedRect: bgRect, cornerRadius: 4)
            context.fill(pill, with: .color(Theme.canvas))
            context.stroke(pill, with: .color((edge.isRework ? Theme.Status.attention : Theme.borderStrong).opacity(0.6)), lineWidth: 1)
            context.draw(resolved, at: mid, anchor: .center)
        }
    }

    private static func cubicMidpoint(start: CGPoint, c1: CGPoint, c2: CGPoint, end: CGPoint) -> CGPoint {
        CGPoint(
            x: 0.125 * start.x + 0.375 * c1.x + 0.375 * c2.x + 0.125 * end.x,
            y: 0.125 * start.y + 0.375 * c1.y + 0.375 * c2.y + 0.125 * end.y
        )
    }

    // MARK: - 节点卡片层（自由拖拽 0ms 跟手 + 跨刷新锁坐标）

    private func nodesLayer(
        projected: TaskExplorationGraphLayout.ProjectedGraph,
        activeHoverID: String?,
        connectedIDs: Set<String>,
        worldSize: CGSize
    ) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(projected.nodes) { positioned in
                let frame = effectiveFrame(for: positioned)
                let isDragging = draggingNodeID == positioned.id
                let isSelected = selectedNodeID == positioned.id
                let isHovered = activeHoverID == positioned.id
                let isDimmed = activeHoverID != nil && !connectedIDs.contains(positioned.id)

                ExplorationNodeCard(
                    node: positioned.node,
                    frameSize: frame.size,
                    isSelected: isSelected,
                    isDragging: isDragging,
                    isHovered: isHovered,
                    isDimmed: isDimmed,
                    onTap: {
                        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                            digestBackStack.removeAll()
                            selectedNodeID = positioned.id
                        }
                    },
                    onHoverChanged: { hovering in
                        guard draggingNodeID == nil else { return }
                        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                            if hovering {
                                hoveredNodeID = positioned.id
                            } else if hoveredNodeID == positioned.id {
                                hoveredNodeID = nil
                            }
                        }
                    }
                )
                .position(x: frame.midX, y: frame.midY)
                .zIndex(isDragging ? 10 : (isSelected ? 5 : (isHovered ? 3 : 1)))
                .highPriorityGesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { value in
                            if dragStartOrigin == nil {
                                dragStartOrigin = frame.origin
                                draggingNodeID = positioned.id
                                hoveredNodeID = nil
                            }
                            guard let start = dragStartOrigin else { return }
                            let nextOrigin = CGPoint(
                                x: start.x + value.translation.width / scale,
                                y: start.y + value.translation.height / scale
                            )
                            var tx = Transaction(animation: nil)
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                nodeOverrides[positioned.id] = nextOrigin
                            }
                        }
                        .onEnded { _ in
                            draggingNodeID = nil
                            dragStartOrigin = nil
                        }
                )
            }
        }
        .frame(width: worldSize.width, height: worldSize.height, alignment: .topLeading)
    }

    // MARK: - 左下角缩放与视图控制条

    private func zoomToolbar(projected: TaskExplorationGraphLayout.ProjectedGraph) -> some View {
        HStack(spacing: 2) {
            toolbarIcon("minus", help: "缩小画布") { zoom(by: 1 / 1.18) }
            Button("\(Int((scale * 100).rounded()))%") {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    scale = 1.0
                }
            }
            .buttonStyle(PaperPressButtonStyle(hoverWash: true))
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Theme.textSecondary)
            .frame(minWidth: 42, minHeight: 24)
            .help("恢复 100% 比例")

            toolbarIcon("plus", help: "放大画布") { zoom(by: 1.18) }

            Rectangle().fill(Theme.border).frame(width: 1, height: 14).padding(.horizontal, 3)

            Button("适配视图") {
                userMovedViewport = false
                fitView(projected: projected, animated: true)
            }
            .buttonStyle(PaperPressButtonStyle(hoverWash: true))
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .help("将完整图谱适配居中到当前视口")

            if !nodeOverrides.isEmpty {
                Button("重置排版") {
                    userMovedViewport = false
                    Theme.Motion.run(Theme.Motion.layout, reduceMotion: reduceMotion) {
                        nodeOverrides.removeAll()
                        fitView(projected: projected, animated: true)
                    }
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: true))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .help("清除手动拖拽位置，恢复自动层级排版")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.border, lineWidth: 1))
    }

    private func toolbarIcon(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(PaperPressButtonStyle(hoverWash: true))
        .help(help)
    }

    // MARK: - 右下角按需交互式 MiniMap（节点 > 4 或超出视口时出现）

    private func shouldShowMiniMap(projected: TaskExplorationGraphLayout.ProjectedGraph, bounds: CGRect) -> Bool {
        if projected.nodes.count >= 8 { return true }
        guard !projected.nodes.isEmpty else { return false }
        let visibleWorld = CGRect(
            x: -offset.width / scale,
            y: -offset.height / scale,
            width: viewportSize.width / scale,
            height: viewportSize.height / scale
        )
        return !visibleWorld.contains(bounds.insetBy(dx: 20, dy: 20))
    }

    private func miniMap(projected: TaskExplorationGraphLayout.ProjectedGraph, bounds: CGRect) -> some View {
        let mapSize = CGSize(width: 148, height: 92)
        let pad: CGFloat = 8
        let innerW = mapSize.width - pad * 2
        let innerH = mapSize.height - pad * 2
        let mapScale = min(innerW / max(bounds.width, 1), innerH / max(bounds.height, 1))
        let contentW = bounds.width * mapScale
        let contentH = bounds.height * mapScale
        let originX = pad + (innerW - contentW) * 0.5
        let originY = pad + (innerH - contentH) * 0.5

        let visibleWorld = CGRect(
            x: -offset.width / scale,
            y: -offset.height / scale,
            width: viewportSize.width / scale,
            height: viewportSize.height / scale
        )
        let vpRect = CGRect(
            x: originX + (visibleWorld.minX - bounds.minX) * mapScale,
            y: originY + (visibleWorld.minY - bounds.minY) * mapScale,
            width: visibleWorld.width * mapScale,
            height: visibleWorld.height * mapScale
        )

        return Canvas { context, _ in
            for n in projected.nodes {
                let f = effectiveFrame(for: n)
                let r = CGRect(
                    x: originX + (f.minX - bounds.minX) * mapScale,
                    y: originY + (f.minY - bounds.minY) * mapScale,
                    width: max(5, f.width * mapScale),
                    height: max(3, f.height * mapScale)
                )
                context.fill(Path(roundedRect: r, cornerRadius: 1.5), with: .color(ExplorationNodeVisual.miniMapColor(for: n.node)))
            }
            let clampedVP = vpRect.intersection(CGRect(origin: .zero, size: mapSize))
            if !clampedVP.isNull {
                let vpPath = Path(roundedRect: clampedVP, cornerRadius: 2)
                context.fill(vpPath, with: .color(Theme.brand.opacity(0.08)))
                context.stroke(vpPath, with: .color(Theme.brand.opacity(0.65)), lineWidth: 1)
            }
        }
        .frame(width: mapSize.width, height: mapSize.height)
        .background(Theme.surface.opacity(0.95), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.border, lineWidth: 1))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let worldX = bounds.minX + (value.location.x - originX) / max(mapScale, 0.001)
                    let worldY = bounds.minY + (value.location.y - originY) / max(mapScale, 0.001)
                    var tx = Transaction(animation: nil)
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        offset = CGSize(
                            width: viewportSize.width * 0.5 - worldX * scale,
                            height: viewportSize.height * 0.5 - worldY * scale
                        )
                    }
                }
        )
        .help("拖动或点击缩略图快速定位画布视口")
    }

    private static func connectedNodeIDs(
        for hoveredID: String?,
        in edges: [TaskExplorationGraphLayout.RoutedEdge]
    ) -> Set<String> {
        guard let hoveredID else { return [] }
        var ids: Set<String> = [hoveredID]
        for routed in edges {
            if routed.edge.sourceID == hoveredID { ids.insert(routed.edge.targetID) }
            if routed.edge.targetID == hoveredID { ids.insert(routed.edge.sourceID) }
        }
        return ids
    }
}

// MARK: - 236pt 编辑部纸面节点卡片

private struct ExplorationNodeCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let node: ExplorationNode
    let frameSize: CGSize
    let isSelected: Bool
    let isDragging: Bool
    let isHovered: Bool
    let isDimmed: Bool
    let onTap: () -> Void
    let onHoverChanged: (Bool) -> Void

    private var cornerRadius: CGFloat { 12 }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if node.kind == .digest {
                // 历史摘要叠纸线框（纯 1px 线框，零阴影）
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Theme.surface2.opacity(0.65))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius)
                            .strokeBorder(Theme.borderStrong.opacity(0.75), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    )
                    .frame(width: frameSize.width, height: frameSize.height)
                    .offset(x: 3, y: 3)
                    .allowsHitTesting(false)
            }

            VStack(alignment: .leading, spacing: 5) {
                // 第 1 行：类型图标 + 短标 + 副标 + 状态/运行指示
                HStack(alignment: .center, spacing: 5) {
                    HStack(spacing: 3.5) {
                        Image(systemName: ExplorationNodeVisual.symbol(for: node))
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(node.badge.isEmpty ? node.kind.badgeTitle : node.badge)
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(ExplorationNodeVisual.badgeForeground(for: node))
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(ExplorationNodeVisual.badgeBackground(for: node), in: RoundedRectangle(cornerRadius: 4))
                    .fixedSize()

                    if !node.subBadge.isEmpty {
                        Text(node.subBadge)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 4)

                    if node.isRunning {
                        RunningSignalBars(animated: !reduceMotion)
                    } else if node.kind == .inherited || node.isReadonly {
                        Text("只读")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1.5)
                            .background(Theme.surface.opacity(0.8), in: RoundedRectangle(cornerRadius: 3.5))
                    } else if !node.statusText.isEmpty {
                        Text(node.statusText)
                            .font(.system(size: 10, weight: node.tone == .attention || node.tone == .error ? .semibold : .medium))
                            .foregroundStyle(node.tone.tint)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }

                // 第 2 行：标题（最多 2 行，已完成清单项轻划淡）
                Text(node.title)
                    .font(.system(size: 12.5, weight: node.kind == .origin || node.kind == .finding ? .semibold : .medium))
                    .foregroundStyle(node.kind == .goal && node.itemDone == true ? Theme.textSecondary : Theme.textPrimary)
                    .strikethrough(node.kind == .goal && node.itemDone == true, color: Theme.Colors.mist)
                    .lineLimit(node.summary.isEmpty ? 2 : 1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                // 第 3 行：高信噪比摘要或底部辅助行
                if !node.summary.isEmpty {
                    Text(MarkdownPlainText.strip(node.summary))
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Spacer(minLength: 0)

                if let footer = footerCaption {
                    HStack(spacing: 4) {
                        Text(footer)
                            .font(.system(size: 10, design: node.branchName != nil ? .monospaced : .default))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                        if node.kind == .digest {
                            Text("查看成员 / 展开")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
            .padding(.leading, ExplorationNodeVisual.leftRailWidth(for: node) > 0 ? 12 : 10)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
            .frame(width: frameSize.width, height: frameSize.height, alignment: .topLeading)
            .background(ExplorationNodeVisual.cardBackground(for: node), in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(alignment: .leading) {
                if let railColor = ExplorationNodeVisual.leftRailColor(for: node) {
                    UnevenRoundedRectangle(
                        topLeadingRadius: cornerRadius,
                        bottomLeadingRadius: cornerRadius,
                        bottomTrailingRadius: 0,
                        topTrailingRadius: 0
                    )
                    .fill(railColor)
                    .frame(width: ExplorationNodeVisual.leftRailWidth(for: node))
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                borderOverlay
            }
            // 左右 6pt 锚点圆点：常态隐藏、悬停或选中显出
            .overlay(alignment: .leading) {
                if isHovered || isSelected || isDragging {
                    portDot.offset(x: -3)
                }
            }
            .overlay(alignment: .trailing) {
                if isHovered || isSelected || isDragging {
                    portDot.offset(x: 3)
                }
            }
        }
        .opacity(cardOpacity)
        .animation(Theme.Motion.value(Theme.Motion.snap, reduceMotion: reduceMotion), value: isDimmed)
        .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: isHovered)
        .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: isSelected)
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius))
        .onHover(perform: onHoverChanged)
        .onTapGesture(perform: onTap)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(node.badge) \(node.title)，\(node.statusText)")
    }

    @ViewBuilder
    private var borderOverlay: some View {
        let isDashed = node.kind == .inherited || node.kind == .digest
        let width: CGFloat = (isSelected || isDragging) ? 1.6
            : (node.isRunning || node.tone == .attention || node.tone == .error ? 1.5 : (isHovered ? 1.25 : 1.0))
        let color: Color = {
            if isSelected || isDragging { return Theme.brand }
            if node.tone == .attention { return Theme.Status.attention }
            if node.tone == .error { return Theme.Status.error }
            if node.isRunning { return Theme.brand }
            if node.kind == .finding { return Theme.Status.positive.opacity(0.6) }
            if node.kind == .inherited { return isHovered ? Theme.brand.opacity(0.7) : Theme.accent }
            if node.kind == .origin || node.kind == .digest || isHovered { return Theme.borderStrong }
            return Theme.border
        }()

        if isDashed && !isSelected && !isDragging {
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(color, style: StrokeStyle(lineWidth: width, lineCap: .round, dash: [4, 3]))
        } else {
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(color, lineWidth: width)
        }
    }

    private var portDot: some View {
        Circle()
            .fill(Theme.surface)
            .overlay(Circle().stroke(Theme.brand, lineWidth: 1.2))
            .frame(width: 6, height: 6)
            .allowsHitTesting(false)
    }

    private var cardOpacity: Double {
        if isDimmed { return 0.32 }
        if node.kind == .intent && !node.isRunning && node.tone != .attention && node.tone != .error {
            return 0.84
        }
        return 1.0
    }

    private var footerCaption: String? {
        if node.kind == .digest { return "已折叠 \(max(1, node.coveredNodeIDs.count)) 项" }
        if let branch = node.branchName, !branch.isEmpty { return branch }
        if let who = node.assigneeLabel, !who.isEmpty { return who }
        if let ts = node.timestamp, ts > 0 { return WorklistText.ago(ts) }
        return nil
    }
}

// MARK: - 运行中 3 条音柱（遵循 Theme.Motion.equalizer，后台窗格自动静止）

private struct RunningSignalBars: View {
    let animated: Bool
    @State private var appActive = NSApp.isActive
    @State private var up = false

    var body: some View {
        let active = animated && appActive
        HStack(alignment: .center, spacing: 1.5) {
            ForEach(0..<3, id: \.self) { i in
                Capsule()
                    .fill(Theme.brand.opacity(0.85))
                    .frame(width: 2, height: height(i, active: active))
            }
        }
        .frame(width: 11, height: 11)
        .id(active)
        .onAppear {
            guard active else { return }
            withAnimation(Theme.Motion.equalizer) { up = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            appActive = false
        }
        .accessibilityHidden(true)
    }

    private func height(_ i: Int, active: Bool) -> CGFloat {
        guard active else { return [5, 9, 7][i] }
        let low: [CGFloat] = [4, 9, 6]
        let high: [CGFloat] = [9, 5, 10]
        return up ? high[i] : low[i]
    }
}
