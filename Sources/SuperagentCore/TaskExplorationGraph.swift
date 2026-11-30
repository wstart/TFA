import CoreGraphics
import CryptoKit
import Foundation

// 任务实时因果探索图谱（`TaskExplorationGraph.swift`）：
// 聚合单个焦点任务内部的全生命周期（需求起点 → 清单项 → 执行轮次 → 执行证据 → 成果沉淀）
// 与跨任务溯源（前置依赖 / 退回衍生 / 经验参考），自动执行 Cold-Digest 冷分支折叠，
// 并提供确定性无环分层布局算法（三色 DFS 去环 → Kahn 最长路径分层 → 4 趟 Barycenter 排序 → 异高防重叠排版）。

/// 探索图谱中的 7 类语义节点。
public enum ExplorationNodeKind: String, Equatable, Hashable, Sendable, CaseIterable {
    case origin, goal, intent, fact, finding, inherited, digest

    public var badgeTitle: String {
        switch self {
        case .origin: return "需求起点"
        case .goal: return "清单项"
        case .intent: return "执行轮次"
        case .fact: return "执行证据"
        case .finding: return "成果沉淀"
        case .inherited: return "跨任务"
        case .digest: return "历史摘要"
        }
    }
}

/// 探索图谱中的 5 类有向因果边。
public enum ExplorationEdgeRelation: String, Equatable, Hashable, Sendable, CaseIterable {
    case spawns
    case derivedFrom = "derived_from"
    case yields
    case proves
    case covers
}

/// 探索图谱单个语义节点（236pt 纸面卡片 + 右侧抽屉就地动作直连字段）。
public struct ExplorationNode: Equatable, Sendable, Identifiable {
    public var id: String
    public var kind: ExplorationNodeKind
    public var badge: String          // 如 "需求起点"、"清单项 #1"、"执行轮次"、"历史摘要"
    public var subBadge: String       // 如 "开发 · #12"、"前置依赖 · A-8"、"已折叠 · 4 项"
    public var title: String
    public var summary: String
    public var detail: String         // 抽屉完整正文
    public var statusText: String
    public var tone: TaskRelationStatusTone
    public var isRunning: Bool
    public var isReadonly: Bool
    public var timestamp: Double?
    // 领域直连字段（供抽屉一键动作）：
    public var itemOrd: Int?
    public var itemDone: Bool?
    public var assigneeLabel: String?
    public var ticketID: Int64?
    public var roleName: String?
    public var sessionName: String?
    public var branchName: String?
    public var reportPath: String?
    public var relatedTaskID: Int64?
    public var knowledgeID: Int64?
    public var canUnlinkKnowledgeID: Int64?
    public var deliverables: String
    public var pitfalls: String
    public var keyFiles: String
    public var coveredNodeIDs: [String]

    public init(
        id: String,
        kind: ExplorationNodeKind,
        badge: String,
        subBadge: String = "",
        title: String,
        summary: String = "",
        detail: String = "",
        statusText: String = "",
        tone: TaskRelationStatusTone = .neutral,
        isRunning: Bool = false,
        isReadonly: Bool = false,
        timestamp: Double? = nil,
        itemOrd: Int? = nil,
        itemDone: Bool? = nil,
        assigneeLabel: String? = nil,
        ticketID: Int64? = nil,
        roleName: String? = nil,
        sessionName: String? = nil,
        branchName: String? = nil,
        reportPath: String? = nil,
        relatedTaskID: Int64? = nil,
        knowledgeID: Int64? = nil,
        canUnlinkKnowledgeID: Int64? = nil,
        deliverables: String = "",
        pitfalls: String = "",
        keyFiles: String = "",
        coveredNodeIDs: [String] = []
    ) {
        self.id = id
        self.kind = kind
        self.badge = badge
        self.subBadge = subBadge
        self.title = title
        self.summary = summary
        self.detail = detail
        self.statusText = statusText
        self.tone = tone
        self.isRunning = isRunning
        self.isReadonly = isReadonly
        self.timestamp = timestamp
        self.itemOrd = itemOrd
        self.itemDone = itemDone
        self.assigneeLabel = assigneeLabel
        self.ticketID = ticketID
        self.roleName = roleName
        self.sessionName = sessionName
        self.branchName = branchName
        self.reportPath = reportPath
        self.relatedTaskID = relatedTaskID
        self.knowledgeID = knowledgeID
        self.canUnlinkKnowledgeID = canUnlinkKnowledgeID
        self.deliverables = deliverables
        self.pitfalls = pitfalls
        self.keyFiles = keyFiles
        self.coveredNodeIDs = coveredNodeIDs
    }
}

/// 探索图谱中的有向因果边。
public struct ExplorationEdge: Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var sourceID: String
    public var targetID: String
    public var relation: ExplorationEdgeRelation
    public var label: String          // 如打回边显示 "打回"，其余默认 ""
    public var isRunning: Bool
    public var isRework: Bool
    public var isCrossTask: Bool

    public init(
        id: String? = nil,
        sourceID: String,
        targetID: String,
        relation: ExplorationEdgeRelation,
        label: String = "",
        isRunning: Bool = false,
        isRework: Bool = false,
        isCrossTask: Bool = false
    ) {
        self.id = id ?? "\(sourceID)->\(targetID):\(relation.rawValue)"
        self.sourceID = sourceID
        self.targetID = targetID
        self.relation = relation
        self.label = label
        self.isRunning = isRunning
        self.isRework = isRework
        self.isCrossTask = isCrossTask
    }
}

/// 围绕 `focusTaskID` 构建的探索图谱原始模型（含未折叠冷节点与 digest 超节点）。
public struct TaskExplorationGraph: Equatable, Sendable, Identifiable {
    public var focusTaskID: Int64
    public var nodes: [ExplorationNode]   // 含原始冷节点与 digest 超节点
    public var edges: [ExplorationEdge]   // 含 covers 边
    public var signature: String
    public var shouldDefaultExpand: Bool
    public var compactHint: String
    public var statsText: String
    public var coldDigestCount: Int
    public var id: Int64 { focusTaskID }

    public init(
        focusTaskID: Int64,
        nodes: [ExplorationNode],
        edges: [ExplorationEdge],
        signature: String,
        shouldDefaultExpand: Bool,
        compactHint: String,
        statsText: String,
        coldDigestCount: Int
    ) {
        self.focusTaskID = focusTaskID
        self.nodes = nodes
        self.edges = edges
        self.signature = signature
        self.shouldDefaultExpand = shouldDefaultExpand
        self.compactHint = compactHint
        self.statsText = statsText
        self.coldDigestCount = coldDigestCount
    }
}

// MARK: - 确定性 DAG 投影与排版引擎

public enum TaskExplorationGraphLayout {
    public static let cardWidth: CGFloat = 236

    public struct PositionedNode: Equatable, Sendable, Identifiable {
        public var node: ExplorationNode
        public var frame: CGRect      // 布局默认坐标（UI 层叠加 prevPos 拖拽偏移）
        public var column: Int
        public var id: String { node.id }

        public init(node: ExplorationNode, frame: CGRect, column: Int) {
            self.node = node
            self.frame = frame
            self.column = column
        }
    }

    public struct RoutedEdge: Equatable, Sendable, Identifiable {
        public var edge: ExplorationEdge
        public var id: String { edge.id }

        public init(edge: ExplorationEdge) {
            self.edge = edge
        }
    }

    public struct ProjectedGraph: Equatable, Sendable {
        public var nodes: [PositionedNode]
        public var edges: [RoutedEdge]
        public var canvasSize: CGSize
        public var coveredMembersByDigest: [String: [ExplorationNode]]

        public init(
            nodes: [PositionedNode],
            edges: [RoutedEdge],
            canvasSize: CGSize,
            coveredMembersByDigest: [String: [ExplorationNode]]
        ) {
            self.nodes = nodes
            self.edges = edges
            self.canvasSize = canvasSize
            self.coveredMembersByDigest = coveredMembersByDigest
        }
    }

    /// `expandColdDigests == false` 时执行 ARTEX `collapseDigestGraph` 折叠 `digest` 超节点并重连外部边；`true` 时隐藏 `digest` 还原真实冷节点与因果边。
    /// 算法：迭代三色 DFS 去环 → Kahn 最长路径列分配（严格保证 source.column < target.column）→ 4 趟正反向 Barycenter 重心交叉最小化 → 异高防重叠居中排布。
    public static func project(_ graph: TaskExplorationGraph, expandColdDigests: Bool = false) -> ProjectedGraph {
        let nodeByID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })

        // 1. 整理每个 digest 覆盖的冷成员（供抽屉穿透查阅与折叠重连）
        var coveredIDsByDigest: [String: [String]] = [:]
        var coveredMembersByDigest: [String: [ExplorationNode]] = [:]
        var ownerDigest: [String: String] = [:]

        let digestNodes = graph.nodes
            .filter { $0.kind == .digest }
            .sorted { ($0.timestamp ?? 0, $0.id) < ($1.timestamp ?? 0, $1.id) }

        var coversEdgesByDigest: [String: [String]] = [:]
        for edge in graph.edges where edge.relation == .covers {
            coversEdgesByDigest[edge.sourceID, default: []].append(edge.targetID)
        }

        for digest in digestNodes {
            var memberSet = Set<String>()
            var orderedIDs: [String] = []
            for cid in digest.coveredNodeIDs + (coversEdgesByDigest[digest.id] ?? []) {
                guard cid != digest.id, let member = nodeByID[cid], member.kind != .digest else { continue }
                if memberSet.insert(cid).inserted {
                    orderedIDs.append(cid)
                }
            }
            let members = orderedIDs
                .compactMap { nodeByID[$0] }
                .sorted { lhs, rhs in
                    let lt = lhs.timestamp ?? 0
                    let rt = rhs.timestamp ?? 0
                    if lt != rt { return lt < rt }
                    return lhs.id < rhs.id
                }
            coveredIDsByDigest[digest.id] = members.map(\.id)
            coveredMembersByDigest[digest.id] = members
            for member in members where ownerDigest[member.id] == nil {
                ownerDigest[member.id] = digest.id
            }
        }

        // 2. collapseDigestGraph：按 expandColdDigests 决定保留 digest 超节点或还原真实冷节点
        let visibleNodes: [ExplorationNode]
        let visibleIDs: Set<String>
        var rawVisibleEdges: [ExplorationEdge] = []

        if expandColdDigests {
            visibleNodes = graph.nodes.filter { $0.kind != .digest }
            visibleIDs = Set(visibleNodes.map(\.id))
            for edge in graph.edges where edge.relation != .covers {
                guard edge.sourceID != edge.targetID,
                      visibleIDs.contains(edge.sourceID),
                      visibleIDs.contains(edge.targetID) else { continue }
                rawVisibleEdges.append(edge)
            }
        } else {
            let hiddenIDs = Set(ownerDigest.keys)
            visibleNodes = graph.nodes.filter { !hiddenIDs.contains($0.id) }
            visibleIDs = Set(visibleNodes.map(\.id))

            struct EdgeMergeKey: Hashable {
                let sourceID: String
                let targetID: String
                let relation: ExplorationEdgeRelation
            }
            var mergedEdges: [EdgeMergeKey: ExplorationEdge] = [:]
            var mergeOrder: [EdgeMergeKey] = []

            for edge in graph.edges where edge.relation != .covers {
                let src = ownerDigest[edge.sourceID] ?? edge.sourceID
                let dst = ownerDigest[edge.targetID] ?? edge.targetID
                guard src != dst, visibleIDs.contains(src), visibleIDs.contains(dst) else { continue }
                let key = EdgeMergeKey(sourceID: src, targetID: dst, relation: edge.relation)
                if var existing = mergedEdges[key] {
                    existing.isRunning = existing.isRunning || edge.isRunning
                    existing.isRework = existing.isRework || edge.isRework
                    existing.isCrossTask = existing.isCrossTask || edge.isCrossTask
                    if existing.label.isEmpty, !edge.label.isEmpty {
                        existing.label = edge.label
                    }
                    mergedEdges[key] = existing
                } else {
                    let rewritten = ExplorationEdge(
                        id: "\(src)->\(dst):\(edge.relation.rawValue)",
                        sourceID: src,
                        targetID: dst,
                        relation: edge.relation,
                        label: edge.label,
                        isRunning: edge.isRunning,
                        isRework: edge.isRework,
                        isCrossTask: edge.isCrossTask
                    )
                    mergedEdges[key] = rewritten
                    mergeOrder.append(key)
                }
            }

            // 若折叠后出现双向边且其中反向为冗余 derived_from，优先剔除反向 derived_from
            let directedPairs = Set(mergeOrder.map { "\($0.sourceID)->\($0.targetID)" })
            for key in mergeOrder {
                guard let edge = mergedEdges[key] else { continue }
                let touchesDigest = (nodeByID[edge.sourceID]?.kind == .digest || nodeByID[edge.targetID]?.kind == .digest)
                if touchesDigest,
                   edge.relation == .derivedFrom,
                   directedPairs.contains("\(edge.targetID)->\(edge.sourceID)"),
                   (nodeByID[edge.sourceID]?.kind == .digest) {
                    continue
                }
                rawVisibleEdges.append(edge)
            }
        }

        guard !visibleNodes.isEmpty else {
            return ProjectedGraph(
                nodes: [],
                edges: [],
                canvasSize: CGSize(width: 320, height: 180),
                coveredMembersByDigest: coveredMembersByDigest
            )
        }

        let visibleByID = Dictionary(uniqueKeysWithValues: visibleNodes.map { ($0.id, $0) })

        // 边去重（同源同目标仅保留最高优先的一条边参与拓扑与渲染，避免双重重叠曲线）
        var dedupByPair: [String: ExplorationEdge] = [:]
        var dedupOrder: [String] = []
        for edge in rawVisibleEdges {
            let pairKey = "\(edge.sourceID)->\(edge.targetID)"
            if let old = dedupByPair[pairKey] {
                if edgePriority(edge) > edgePriority(old) {
                    dedupByPair[pairKey] = edge
                }
            } else {
                dedupByPair[pairKey] = edge
                dedupOrder.append(pairKey)
            }
        }
        let candidateEdges = dedupOrder.compactMap { dedupByPair[$0] }

        // 3. 迭代三色 DFS 去环（white=0, gray=1, black=2）
        var outgoingIndices: [String: [Int]] = [:]
        var rawInDegree: [String: Int] = Dictionary(uniqueKeysWithValues: visibleNodes.map { ($0.id, 0) })
        for (idx, edge) in candidateEdges.enumerated() {
            outgoingIndices[edge.sourceID, default: []].append(idx)
            rawInDegree[edge.targetID, default: 0] += 1
        }
        for key in outgoingIndices.keys {
            outgoingIndices[key]?.sort { a, b in
                let ea = candidateEdges[a], eb = candidateEdges[b]
                let pa = edgePriority(ea), pb = edgePriority(eb)
                if pa != pb { return pa > pb }
                return ea.targetID < eb.targetID
            }
        }

        let orderedNodeIDs = visibleNodes
            .sorted { lhs, rhs in
                let lZero = (rawInDegree[lhs.id] ?? 0) == 0
                let rZero = (rawInDegree[rhs.id] ?? 0) == 0
                if lZero != rZero { return lZero }
                return stableNodeOrder(lhs, rhs)
            }
            .map(\.id)

        var color: [String: Int] = Dictionary(uniqueKeysWithValues: visibleNodes.map { ($0.id, 0) })
        var droppedEdgeIndices = Set<Int>()

        for startID in orderedNodeIDs where color[startID] == 0 {
            color[startID] = 1
            var stack: [(nodeID: String, nextOut: Int)] = [(startID, 0)]
            while !stack.isEmpty {
                let topIdx = stack.count - 1
                let u = stack[topIdx].nodeID
                let outList = outgoingIndices[u] ?? []
                if stack[topIdx].nextOut >= outList.count {
                    color[u] = 2
                    stack.removeLast()
                    continue
                }
                let edgeIdx = outList[stack[topIdx].nextOut]
                stack[topIdx].nextOut += 1
                let v = candidateEdges[edgeIdx].targetID
                switch color[v] ?? 0 {
                case 1:
                    // 返祖边（成环）：剥除
                    droppedEdgeIndices.insert(edgeIdx)
                case 0:
                    color[v] = 1
                    stack.append((v, 0))
                default:
                    break
                }
            }
        }

        let dagEdges = candidateEdges.enumerated()
            .filter { !droppedEdgeIndices.contains($0.offset) }
            .map(\.element)

        // 4. Kahn 拓扑排序 + 最长路径列分配（严格保证 source.column < target.column）
        var dagOut: [String: [String]] = [:]
        var dagIn: [String: [String]] = [:]
        var inDeg: [String: Int] = Dictionary(uniqueKeysWithValues: visibleNodes.map { ($0.id, 0) })
        for edge in dagEdges {
            dagOut[edge.sourceID, default: []].append(edge.targetID)
            dagIn[edge.targetID, default: []].append(edge.sourceID)
            inDeg[edge.targetID, default: 0] += 1
        }

        var ready = visibleNodes
            .filter { (inDeg[$0.id] ?? 0) == 0 }
            .sorted(by: stableNodeOrder)
            .map(\.id)
        var topoOrder: [String] = []
        topoOrder.reserveCapacity(visibleNodes.count)
        var readyHead = 0
        while readyHead < ready.count {
            let u = ready[readyHead]
            readyHead += 1
            topoOrder.append(u)
            let neighbors = (dagOut[u] ?? []).sorted { a, b in
                guard let na = visibleByID[a], let nb = visibleByID[b] else { return a < b }
                return stableNodeOrder(na, nb)
            }
            for v in neighbors {
                let nextDeg = (inDeg[v] ?? 1) - 1
                inDeg[v] = nextDeg
                if nextDeg == 0 {
                    ready.append(v)
                }
            }
        }
        // 防御性兜底：若存在任何孤立未进队列节点，补入拓扑序
        if topoOrder.count < visibleNodes.count {
            let inTopo = Set(topoOrder)
            for n in visibleNodes.sorted(by: stableNodeOrder) where !inTopo.contains(n.id) {
                topoOrder.append(n.id)
            }
        }

        var columnByID: [String: Int] = Dictionary(uniqueKeysWithValues: visibleNodes.map { ($0.id, 0) })
        for u in topoOrder {
            let cu = columnByID[u] ?? 0
            for v in dagOut[u] ?? [] {
                let candidate = cu + 1
                if candidate > (columnByID[v] ?? 0) {
                    columnByID[v] = candidate
                }
            }
        }

        // 将上游无入边的独立跨任务节点尽量紧贴其直接下游所在列左侧 1 列，减少跨多列超长连线
        for u in topoOrder.reversed() {
            guard (dagIn[u] ?? []).isEmpty, let outs = dagOut[u], !outs.isEmpty else { continue }
            if let minTargetCol = outs.compactMap({ columnByID[$0] }).min(), minTargetCol > 1 {
                columnByID[u] = minTargetCol - 1
            }
        }

        // 规整列号从 0 连续编号（去除前导空列）
        let usedCols = Set(columnByID.values).sorted()
        let colCompactMap = Dictionary(uniqueKeysWithValues: usedCols.enumerated().map { ($0.element, $0.offset) })
        for id in columnByID.keys {
            columnByID[id] = colCompactMap[columnByID[id] ?? 0] ?? 0
        }

        let maxCol = max(0, usedCols.count - 1)
        var columns: [[String]] = Array(repeating: [], count: maxCol + 1)
        for node in visibleNodes {
            let col = columnByID[node.id] ?? 0
            columns[col].append(node.id)
        }
        for c in 0...maxCol {
            columns[c].sort { a, b in
                guard let na = visibleByID[a], let nb = visibleByID[b] else { return a < b }
                return stableNodeOrder(na, nb)
            }
        }

        // 5. 4 趟正反向 Barycenter 重心交叉最小化
        func buildRowIndexMap() -> [String: Double] {
            var map: [String: Double] = [:]
            for c in 0...maxCol {
                for (rowIdx, id) in columns[c].enumerated() {
                    map[id] = Double(rowIdx)
                }
            }
            return map
        }

        if maxCol >= 1 {
            for pass in 0..<4 {
                let forward = (pass % 2 == 0)
                let colRange: [Int] = forward ? Array(1...maxCol) : Array((0..<maxCol).reversed())
                for c in colRange {
                    let rowIdx = buildRowIndexMap()
                    var bary: [String: Double] = [:]
                    for (idx, id) in columns[c].enumerated() {
                        let refs = forward ? (dagIn[id] ?? []) : (dagOut[id] ?? [])
                        let vals = refs.compactMap { rowIdx[$0] }
                        bary[id] = vals.isEmpty ? Double(idx) : (vals.reduce(0, +) / Double(vals.count))
                    }
                    columns[c].sort { a, b in
                        let ba = bary[a] ?? 0
                        let bb = bary[b] ?? 0
                        if abs(ba - bb) > 0.0001 { return ba < bb }
                        guard let na = visibleByID[a], let nb = visibleByID[b] else { return a < b }
                        return stableNodeOrder(na, nb)
                    }
                }
            }
        }

        // 6. 异高防重叠居中排布
        let colGap: CGFloat = 68
        let rowGap: CGFloat = 20
        let padX: CGFloat = 32
        let padY: CGFloat = 28

        var heightsByID: [String: CGFloat] = [:]
        var colHeights: [CGFloat] = Array(repeating: 0, count: maxCol + 1)
        for c in 0...maxCol {
            var totalH: CGFloat = 0
            for (idx, id) in columns[c].enumerated() {
                let h = estimatedCardHeight(for: visibleByID[id]!)
                heightsByID[id] = h
                if idx > 0 { totalH += rowGap }
                totalH += h
            }
            colHeights[c] = totalH
        }
        let maxHeight = colHeights.max() ?? 100

        var positioned: [PositionedNode] = []
        positioned.reserveCapacity(visibleNodes.count)
        for c in 0...maxCol {
            let x = padX + CGFloat(c) * (cardWidth + colGap)
            var y = padY + (maxHeight - colHeights[c]) * 0.5
            for id in columns[c] {
                let node = visibleByID[id]!
                let h = heightsByID[id] ?? 96
                let frame = CGRect(x: x.rounded(), y: y.rounded(), width: cardWidth, height: h)
                positioned.append(PositionedNode(node: node, frame: frame, column: c))
                y += h + rowGap
            }
        }

        let totalWidth = max(padX * 2 + CGFloat(maxCol + 1) * cardWidth + CGFloat(maxCol) * colGap, 320)
        let totalHeight = max(padY * 2 + maxHeight, 220)
        let routedEdges = dagEdges.map { RoutedEdge(edge: $0) }

        return ProjectedGraph(
            nodes: positioned,
            edges: routedEdges,
            canvasSize: CGSize(width: totalWidth.rounded(), height: totalHeight.rounded()),
            coveredMembersByDigest: coveredMembersByDigest
        )
    }

    private static func estimatedCardHeight(for node: ExplorationNode) -> CGFloat {
        var h: CGFloat = 88
        if node.title.count > 16 { h += 14 }
        if !node.summary.isEmpty {
            h += node.summary.count > 22 ? 20 : 12
        }
        if node.kind == .digest || node.kind == .finding {
            h = max(h, 108)
        }
        return min(max(h, 88), 124)
    }

    private static func edgePriority(_ e: ExplorationEdge) -> Int {
        switch e.relation {
        case .spawns: return 5
        case .proves: return 4
        case .yields: return 3
        case .derivedFrom: return e.isRework ? 4 : 2
        case .covers: return 1
        }
    }

    private static func kindOrder(_ kind: ExplorationNodeKind) -> Int {
        switch kind {
        case .origin: return 0
        case .goal: return 1
        case .intent: return 2
        case .fact: return 3
        case .digest: return 4
        case .finding: return 5
        case .inherited: return 6
        }
    }

    private static func stableNodeOrder(_ lhs: ExplorationNode, _ rhs: ExplorationNode) -> Bool {
        let lk = kindOrder(lhs.kind)
        let rk = kindOrder(rhs.kind)
        if lk != rk { return lk < rk }
        if let lo = lhs.itemOrd, let ro = rhs.itemOrd, lo != ro { return lo < ro }
        if let lt = lhs.ticketID, let rt = rhs.ticketID, lt != rt { return lt < rt }
        let lts = lhs.timestamp ?? 0
        let rts = rhs.timestamp ?? 0
        if lts != rts { return lts < rts }
        return lhs.id < rhs.id
    }
}

// MARK: - 引擎图谱聚合（焦点任务全生命周期 + 跨任务关联 + Cold-Digest）

extension SuperagentEngine {
    /// 构建指定焦点任务的实时因果探索图谱（包含内部生命周期节点、跨任务只读溯源节点与自动 Cold-Digest 折叠超节点）。
    public func taskExplorationGraph(for focusTaskID: Int64, maxDepth: Int = 3) throws -> TaskExplorationGraph {
        let focusView = try taskView(focusTaskID)
        let task = focusView.task
        let taskEvents = (try? store.events(taskID: focusTaskID, limit: 120)) ?? []
        let relationTree = try taskRelationTree(for: focusTaskID, maxDepth: maxDepth)

        var nodes: [ExplorationNode] = []
        var edges: [ExplorationEdge] = []
        var nodeIDs = Set<String>()

        func appendNode(_ node: ExplorationNode) {
            guard nodeIDs.insert(node.id).inserted else { return }
            nodes.append(node)
        }
        func appendEdge(_ edge: ExplorationEdge) {
            guard edge.sourceID != edge.targetID else { return }
            if !edges.contains(where: { $0.id == edge.id }) {
                edges.append(edge)
            }
        }

        // 1. 需求起点（origin）
        let originID = "origin:\(focusTaskID)"
        let (focusStatusText, focusTone) = Self.relationStatus(for: focusView)
        let originRunning = focusView.tickets.contains { $0.stage == .working(queued: false) }
        let reqClean = task.request.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleClean = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let originSummary: String = {
            if !reqClean.isEmpty, reqClean != titleClean {
                return Self.compactSnippet(reqClean, limit: 120)
            }
            var meta: [String] = []
            if !task.scope.isEmpty {
                meta.append("目录 \(URL(fileURLWithPath: task.scope).lastPathComponent)")
            }
            if !task.owner.isEmpty { meta.append("负责人 \(task.owner)") }
            if task.priority != .medium { meta.append("优先级 \(task.priority.label)") }
            return meta.joined(separator: " · ")
        }()
        let originSubBadge: String = {
            if let oid = task.originID, !oid.isEmpty {
                return "\(task.source.label) · \(task.label) · T-\(oid)"
            }
            return "\(task.source.label) · \(task.label)"
        }()
        let originDetail: String = {
            var parts: [String] = []
            if !reqClean.isEmpty { parts.append(reqClean) }
            var meta: [String] = ["来源：\(task.source.label)"]
            if !task.scope.isEmpty { meta.append("项目目录：\(task.scope)") }
            if !task.owner.isEmpty { meta.append("负责人：\(task.owner)") }
            meta.append("优先级：\(task.priority.label)")
            if let due = task.due { meta.append("截止：\(Self.formatDay(due))") }
            parts.append(meta.joined(separator: " · "))
            return parts.joined(separator: "\n\n")
        }()
        appendNode(ExplorationNode(
            id: originID,
            kind: .origin,
            badge: ExplorationNodeKind.origin.badgeTitle,
            subBadge: originSubBadge,
            title: titleClean.isEmpty ? task.label : titleClean,
            summary: originSummary,
            detail: originDetail,
            statusText: focusStatusText,
            tone: focusTone,
            isRunning: originRunning,
            isReadonly: !task.isOpen && task.status != .done,
            timestamp: task.createdAt,
            relatedTaskID: focusTaskID,
            knowledgeID: focusView.knowledge?.id
        ))

        // 2. 清单项（goal）
        var goalIDByItemID: [Int64: String] = [:]
        var goalIDByOrd: [Int: String] = [:]
        for item in focusView.items.sorted(by: { $0.ord < $1.ord }) {
            let gid = "goal:\(focusTaskID):\(item.ord)"
            goalIDByItemID[item.id] = gid
            goalIDByOrd[item.ord] = gid

            let (itemStatusText, itemTone): (String, TaskRelationStatusTone) = {
                switch item.status {
                case .done: return ("已完成", .positive)
                case .blocked: return ("受阻", .attention)
                case .doing: return ("工作中", .active)
                case .todo:
                    if let link = focusView.linked[item.ord] {
                        return ("→ A-\(link.link.toTaskID)", .neutral)
                    }
                    return item.assignee == .unassigned ? ("待分配", .neutral) : ("待做", .neutral)
                }
            }()
            let itemSummaryClean = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            let goalSummary: String = {
                if !itemSummaryClean.isEmpty { return Self.compactSnippet(itemSummaryClean, limit: 110) }
                if let link = focusView.linked[item.ord] {
                    return "已退回为子任务 A-\(link.link.toTaskID)"
                }
                return ""
            }()
            let goalDetail: String = {
                var lines = [item.text]
                if !itemSummaryClean.isEmpty {
                    lines.append("执行摘要：\n\(itemSummaryClean)")
                }
                return lines.joined(separator: "\n\n")
            }()
            appendNode(ExplorationNode(
                id: gid,
                kind: .goal,
                badge: "清单项 #\(item.ord)",
                subBadge: item.assignee.label,
                title: item.text,
                summary: goalSummary,
                detail: goalDetail,
                statusText: itemStatusText,
                tone: itemTone,
                isRunning: item.status == .doing,
                isReadonly: !task.isOpen && task.status != .done,
                timestamp: item.doneAt ?? item.startedAt ?? task.createdAt,
                itemOrd: item.ord,
                itemDone: item.status == .done,
                assigneeLabel: item.assignee.label,
                ticketID: item.ticketID
            ))
            appendEdge(ExplorationEdge(
                sourceID: originID,
                targetID: gid,
                relation: .spawns,
                isRunning: item.status == .doing
            ))
        }

        // 3. 执行轮次（intent）与工单级执行证据（fact）
        let sortedTickets = focusView.tickets.sorted { $0.id < $1.id }
        var lastTicketByItemID: [Int64: TicketView] = [:]
        var ticketMetaByID: [Int64: TicketView] = [:]
        var intentIDs = Set<String>()
        var primaryFactIDs: [String] = []
        var capturedReportTexts = Set<String>()

        for tv in sortedTickets {
            ticketMetaByID[tv.id] = tv
            let iid = "intent:\(tv.id)"
            intentIDs.insert(iid)

            let role = tv.ticket.role.isEmpty ? "执行者" : tv.ticket.role
            let isReview = tv.ticket.reviewOf != nil
            let running = tv.stage == .working(queued: false)
            let tone = Self.ticketTone(for: tv)

            // 找该工单关联的清单项（优先 ticket.itemIDs，其次 items 中 ticketID == tv.id）
            var matchedItemIDs = tv.ticket.itemIDs.filter { goalIDByItemID[$0] != nil }
            if matchedItemIDs.isEmpty {
                matchedItemIDs = focusView.items.filter { $0.ticketID == tv.id }.map(\.id)
            }

            // 识别是否属于对同一清单项的返工/重派轮次
            var priorReworkTickets: [TicketView] = []
            if !isReview {
                for itemID in matchedItemIDs {
                    if let prev = lastTicketByItemID[itemID], prev.id < tv.id {
                        if !priorReworkTickets.contains(where: { $0.id == prev.id }) {
                            priorReworkTickets.append(prev)
                        }
                    }
                }
            }
            let isReworkRound = !priorReworkTickets.isEmpty

            let subBadge: String = {
                if isReview { return "\(role)评审 · #\(tv.id)" }
                if isReworkRound { return "\(role) · 打回重做 · #\(tv.id)" }
                return "\(role) · #\(tv.id)"
            }()
            let intentSummary: String = {
                if let ask = tv.ticket.attention?.trimmingCharacters(in: .whitespacesAndNewlines), !ask.isEmpty {
                    return Self.compactSnippet("提问：\(ask)", limit: 110)
                }
                if let err = tv.ticket.deliveryError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
                    return Self.compactSnippet("送达异常：\(err)", limit: 110)
                }
                let report = tv.ticket.reportSummary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !report.isEmpty { return Self.compactSnippet(report, limit: 110) }
                let ack = tv.ticket.ack.trimmingCharacters(in: .whitespacesAndNewlines)
                if !ack.isEmpty { return Self.compactSnippet(ack, limit: 110) }
                return tv.stage.label
            }()
            let intentDetail: String = {
                var sections: [String] = ["角色：\(role) · 工单 #\(tv.id) · 状态：\(tv.stage.label)"]
                if !tv.ticket.branch.isEmpty { sections.append("分支：\(tv.ticket.branch)") }
                let ack = tv.ticket.ack.trimmingCharacters(in: .whitespacesAndNewlines)
                if !ack.isEmpty { sections.append("接单确认：\n\(ack)") }
                if let ask = tv.ticket.attention?.trimmingCharacters(in: .whitespacesAndNewlines), !ask.isEmpty {
                    sections.append("待答问题：\n\(ask)")
                }
                if let err = tv.ticket.deliveryError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
                    sections.append("送达异常：\n\(err)")
                }
                let report = tv.ticket.reportSummary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !report.isEmpty { sections.append("最新回报：\n\(report)") }
                return sections.joined(separator: "\n\n")
            }()

            appendNode(ExplorationNode(
                id: iid,
                kind: .intent,
                badge: ExplorationNodeKind.intent.badgeTitle,
                subBadge: subBadge,
                title: tv.ticket.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "工单 #\(tv.id)" : tv.ticket.title,
                summary: intentSummary,
                detail: intentDetail,
                statusText: tv.stage.label,
                tone: tone,
                isRunning: running,
                isReadonly: !tv.ticket.isOpen,
                timestamp: tv.ticket.reportAt ?? tv.ticket.endedAt ?? tv.ticket.turnAt ?? tv.ticket.createdAt,
                assigneeLabel: role,
                ticketID: tv.id,
                roleName: role,
                sessionName: tv.ticket.session.isEmpty ? nil : tv.ticket.session,
                branchName: tv.ticket.branch.isEmpty ? nil : tv.ticket.branch,
                reportPath: tv.ticket.reportPath
            ))

            // 接入边：评审单接在被评审工单之后；返工重做单接在前一轮工单之后；首轮单接在清单项（或起点）之后
            if let reviewedID = tv.ticket.reviewOf, intentIDs.contains("intent:\(reviewedID)") {
                appendEdge(ExplorationEdge(
                    sourceID: "intent:\(reviewedID)",
                    targetID: iid,
                    relation: .derivedFrom,
                    label: "评审",
                    isRunning: running
                ))
            } else if !matchedItemIDs.isEmpty {
                for itemID in matchedItemIDs {
                    if let prev = lastTicketByItemID[itemID], prev.id < tv.id {
                        appendEdge(ExplorationEdge(
                            sourceID: "intent:\(prev.id)",
                            targetID: iid,
                            relation: .derivedFrom,
                            label: "打回",
                            isRunning: running,
                            isRework: true
                        ))
                    } else if let gid = goalIDByItemID[itemID] {
                        appendEdge(ExplorationEdge(
                            sourceID: gid,
                            targetID: iid,
                            relation: .spawns,
                            isRunning: running
                        ))
                    }
                    if !isReview {
                        lastTicketByItemID[itemID] = tv
                    }
                }
            } else {
                appendEdge(ExplorationEdge(
                    sourceID: originID,
                    targetID: iid,
                    relation: .spawns,
                    isRunning: running
                ))
            }

            // 工单产出的执行证据（fact）
            let reportClean = tv.ticket.reportSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            let askClean = tv.ticket.attention?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let errClean = tv.ticket.deliveryError?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let branchClean = tv.ticket.branch.trimmingCharacters(in: .whitespacesAndNewlines)
            let reportPathClean = tv.ticket.reportPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !reportClean.isEmpty || !askClean.isEmpty || !errClean.isEmpty || !branchClean.isEmpty || !reportPathClean.isEmpty {
                let fid = "fact:ticket:\(tv.id)"
                let (factSubBadge, factTitle, factTone, factBody): (String, String, TaskRelationStatusTone, String) = {
                    if !askClean.isEmpty {
                        return ("提问", "工单 #\(tv.id) 待你回答", .attention, askClean)
                    }
                    if !errClean.isEmpty {
                        return ("送达异常", "工单 #\(tv.id) 送达失败", .error, errClean)
                    }
                    if tv.ticket.reportState == .failed {
                        return ("失败回报", "工单 #\(tv.id) 执行失败", .error, reportClean.isEmpty ? "执行失败" : reportClean)
                    }
                    if tv.ticket.reportState == .blocked {
                        return ("受阻说明", "工单 #\(tv.id) 执行受阻", .attention, reportClean.isEmpty ? "执行受阻" : reportClean)
                    }
                    if !reportClean.isEmpty {
                        let sub = branchClean.isEmpty ? (isReview ? "评审结论" : "回报") : "回报 · \(branchClean)"
                        let title = isReview ? "评审回报 #\(tv.id)" : "工单 #\(tv.id) 回报"
                        let t: TaskRelationStatusTone = (tv.ticket.reportState == .ready || tv.ticket.status == .done) ? .positive : .neutral
                        return (sub, title, t, reportClean)
                    }
                    if !branchClean.isEmpty {
                        return ("代码改动", "分支 \(branchClean)", .neutral, "已在分支 \(branchClean) 准备代码改动。")
                    }
                    return ("报告产物", "工单 #\(tv.id) 产物报告", .positive, reportPathClean)
                }()

                if !reportClean.isEmpty { capturedReportTexts.insert(reportClean) }
                if !askClean.isEmpty { capturedReportTexts.insert(askClean) }

                var factDetailParts = [factBody]
                if !branchClean.isEmpty { factDetailParts.append("分支：\(branchClean)") }
                if !reportPathClean.isEmpty { factDetailParts.append("报告文件：\(reportPathClean)") }

                appendNode(ExplorationNode(
                    id: fid,
                    kind: .fact,
                    badge: ExplorationNodeKind.fact.badgeTitle,
                    subBadge: factSubBadge,
                    title: factTitle,
                    summary: Self.compactSnippet(factBody, limit: 115),
                    detail: factDetailParts.joined(separator: "\n\n"),
                    statusText: factSubBadge,
                    tone: factTone,
                    isRunning: false,
                    isReadonly: true,
                    timestamp: tv.ticket.reportAt ?? tv.ticket.updatedAt,
                    ticketID: tv.id,
                    roleName: role,
                    sessionName: tv.ticket.session.isEmpty ? nil : tv.ticket.session,
                    branchName: branchClean.isEmpty ? nil : branchClean,
                    reportPath: reportPathClean.isEmpty ? nil : reportPathClean
                ))
                appendEdge(ExplorationEdge(
                    sourceID: iid,
                    targetID: fid,
                    relation: .yields
                ))
                if factTone == .positive || tv.ticket.status == .done || tv.ticket.reportState == .ready {
                    primaryFactIDs.append(fid)
                }
            }
        }

        // 4. 清单项独立摘要证据（避免与工单 reportSummary 重复，兼容历史不同截断长度的前缀一致文本）
        for item in focusView.items.sorted(by: { $0.ord < $1.ord }) {
            let clean = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            let isDuplicateOfTicketReport = capturedReportTexts.contains(clean) || capturedReportTexts.contains { captured in
                let minLen = min(captured.count, clean.count)
                return minLen >= 160 && (clean.hasPrefix(captured) || captured.hasPrefix(clean))
            }
            guard !clean.isEmpty, !isDuplicateOfTicketReport else { continue }
            let fid = "fact:item:\(focusTaskID):\(item.ord)"
            appendNode(ExplorationNode(
                id: fid,
                kind: .fact,
                badge: ExplorationNodeKind.fact.badgeTitle,
                subBadge: "摘要",
                title: "第 \(item.ord) 项执行摘要",
                summary: Self.compactSnippet(clean, limit: 115),
                detail: clean,
                statusText: item.status == .done ? "已完成" : "摘要",
                tone: item.status == .done ? .positive : .neutral,
                isRunning: false,
                isReadonly: false,
                timestamp: item.doneAt ?? task.updatedAt,
                itemOrd: item.ord,
                itemDone: item.status == .done,
                assigneeLabel: item.assignee.label,
                ticketID: item.ticketID
            ))
            let parentID: String = {
                if let tid = item.ticketID, intentIDs.contains("intent:\(tid)") { return "intent:\(tid)" }
                return goalIDByOrd[item.ord] ?? originID
            }()
            appendEdge(ExplorationEdge(
                sourceID: parentID,
                targetID: fid,
                relation: .yields
            ))
            if item.status == .done {
                primaryFactIDs.append(fid)
            }
        }

        // 5. 关键时间线事件证据（打回意见 / 人工回答 / 协作留言，最多保留最近 6 条高信噪比记录）
        let keyEvents = taskEvents.filter { ev in
            let k = ev.kind.lowercased()
            let t = ev.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, !capturedReportTexts.contains(t) else { return false }
            return k.contains("reject") || k.contains("answer") || k.contains("comment") || k.contains("audit")
                || t.contains("打回") || t.contains("留言") || t.contains("回答")
        }.suffix(6)
        for ev in keyEvents {
            let fid = "fact:event:\(ev.id)"
            let k = ev.kind.lowercased()
            let isReject = k.contains("reject") || ev.text.contains("打回")
            let subBadge = isReject ? "打回意见" : (k.contains("answer") || ev.text.contains("回答") ? "回答" : "留言")
            let parentID: String = {
                if let tid = ev.ticketID, intentIDs.contains("intent:\(tid)") { return "intent:\(tid)" }
                return originID
            }()
            appendNode(ExplorationNode(
                id: fid,
                kind: .fact,
                badge: ExplorationNodeKind.fact.badgeTitle,
                subBadge: subBadge,
                title: isReject ? "打回修改意见" : (subBadge == "回答" ? "人工回答" : "协作留言"),
                summary: Self.compactSnippet(ev.text, limit: 115),
                detail: ev.text,
                statusText: subBadge,
                tone: isReject ? .attention : .neutral,
                isRunning: false,
                isReadonly: true,
                timestamp: ev.at,
                ticketID: ev.ticketID
            ))
            appendEdge(ExplorationEdge(
                sourceID: parentID,
                targetID: fid,
                relation: .yields,
                isRework: isReject
            ))
        }

        // 6. 成果沉淀（finding：任务结果 / 自动评审结论 / 沉淀知识卡）
        var findingNodeID: String?
        let kb = focusView.knowledge.flatMap { $0.archived ? nil : $0 }
        let resultClean = task.resultSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let reviewClean = focusView.reviewSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if kb != nil || !resultClean.isEmpty || !reviewClean.isEmpty {
            let fid = kb.map { "finding:kb:\($0.id)" } ?? "finding:task:\(focusTaskID)"
            findingNodeID = fid
            let findingTitle: String = {
                if let kb { return kb.title.isEmpty ? task.title : kb.title }
                return task.status == .done ? "任务交付结论" : "阶段评审结论"
            }()
            let findingSubBadge: String = {
                if let kb { return "知识卡 \(kb.kbLabel)" }
                return task.status == .done ? "任务结果" : "评审结论"
            }()
            let findingSummarySource: String = {
                if let kb, !kb.tldr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return kb.tldr }
                if !resultClean.isEmpty { return resultClean }
                return reviewClean
            }()
            let deliverablesText = kb?.outcomes.joined(separator: "\n") ?? ""
            let pitfallsText = kb?.pitfalls.joined(separator: "\n") ?? ""
            let keyFilesText = kb?.files.joined(separator: "\n") ?? ""
            var detailSections: [String] = []
            if !findingSummarySource.isEmpty { detailSections.append(findingSummarySource) }
            if !deliverablesText.isEmpty { detailSections.append("交付要点：\n\(deliverablesText)") }
            if !pitfallsText.isEmpty { detailSections.append("避坑记录：\n\(pitfallsText)") }
            if !keyFilesText.isEmpty { detailSections.append("涉及文件：\n\(keyFilesText)") }

            appendNode(ExplorationNode(
                id: fid,
                kind: .finding,
                badge: ExplorationNodeKind.finding.badgeTitle,
                subBadge: findingSubBadge,
                title: findingTitle,
                summary: Self.compactSnippet(findingSummarySource, limit: 120),
                detail: detailSections.joined(separator: "\n\n"),
                statusText: task.status == .done ? "已沉淀" : "阶段结论",
                tone: .positive,
                isRunning: false,
                isReadonly: false,
                timestamp: kb?.updatedAt ?? task.updatedAt,
                relatedTaskID: focusTaskID,
                knowledgeID: kb?.id,
                deliverables: deliverablesText,
                pitfalls: pitfallsText,
                keyFiles: keyFilesText
            ))

            let proveSources: [String] = {
                if !primaryFactIDs.isEmpty { return primaryFactIDs }
                let doneIntents = sortedTickets
                    .filter { $0.ticket.status == .done || $0.ticket.reportState == .ready }
                    .map { "intent:\($0.id)" }
                if !doneIntents.isEmpty { return doneIntents }
                let doneGoals = focusView.items
                    .filter { $0.status == .done }
                    .compactMap { goalIDByOrd[$0.ord] }
                if !doneGoals.isEmpty { return doneGoals }
                return [originID]
            }()
            for src in proveSources {
                appendEdge(ExplorationEdge(
                    sourceID: src,
                    targetID: fid,
                    relation: .proves
                ))
            }
        }

        // 7. 跨任务只读溯源节点（inherited：前置依赖 / 退回衍生 / 经验参考）
        let relatedNodes = relationTree.allNodes.filter { !$0.isFocus }
        if !relatedNodes.isEmpty {
            let relatedKBIDs = relatedNodes.compactMap(\.knowledgeID)
            let relatedKBs = (try? store.knowledgeEntries(ids: relatedKBIDs)) ?? [:]

            for rn in relatedNodes {
                let nid = "inherited:\(rn.id)"
                let relKind = rn.relationToFocus ?? rn.relationFromParent
                let relLabel = relKind?.label ?? "关联溯源"
                let subBadge = "\(relLabel) · \(rn.label)"
                let entry = rn.knowledgeID.flatMap { relatedKBs[$0] }
                let deliverables = entry?.outcomes.joined(separator: "\n") ?? ""
                let pitfalls = entry?.pitfalls.joined(separator: "\n") ?? ""
                let keyFiles = entry?.files.joined(separator: "\n") ?? ""
                var detailParts: [String] = []
                if rn.totalCount > 0 {
                    detailParts.append("进度：\(rn.doneCount) / \(rn.totalCount) · 状态：\(rn.statusText)")
                }
                if !rn.summary.isEmpty { detailParts.append(rn.summary) }
                if !deliverables.isEmpty { detailParts.append("交付要点：\n\(deliverables)") }
                if !pitfalls.isEmpty { detailParts.append("避坑记录：\n\(pitfalls)") }

                appendNode(ExplorationNode(
                    id: nid,
                    kind: .inherited,
                    badge: ExplorationNodeKind.inherited.badgeTitle,
                    subBadge: subBadge,
                    title: rn.title,
                    summary: rn.summary,
                    detail: detailParts.joined(separator: "\n\n"),
                    statusText: rn.statusText,
                    tone: rn.statusTone,
                    isRunning: false,
                    isReadonly: true,
                    timestamp: entry?.updatedAt,
                    relatedTaskID: rn.taskID,
                    knowledgeID: rn.knowledgeID,
                    canUnlinkKnowledgeID: rn.canUnlinkFromFocus,
                    deliverables: deliverables,
                    pitfalls: pitfalls,
                    keyFiles: keyFiles
                ))
            }

            let focusKeyStr = "task:\(focusTaskID)"
            for relEdge in relationTree.edges {
                let src: String
                let dst: String
                let edgeLabel = relEdge.kind.label
                if relEdge.toID == focusKeyStr {
                    src = "inherited:\(relEdge.fromID)"
                    dst = originID
                } else if relEdge.fromID == focusKeyStr {
                    dst = "inherited:\(relEdge.toID)"
                    switch relEdge.kind {
                    case .handback(let ord):
                        src = goalIDByOrd[ord] ?? originID
                    case .experience:
                        src = findingNodeID ?? originID
                    case .dependency:
                        src = originID
                    }
                } else {
                    src = "inherited:\(relEdge.fromID)"
                    dst = "inherited:\(relEdge.toID)"
                }
                guard nodeIDs.contains(src), nodeIDs.contains(dst) else { continue }
                appendEdge(ExplorationEdge(
                    sourceID: src,
                    targetID: dst,
                    relation: .derivedFrom,
                    label: edgeLabel,
                    isCrossTask: true
                ))
            }
        }

        // 8. Cold-Digest 自动冷分支折叠
        let coldDigests = Self.buildColdDigests(nodes: nodes, edges: edges, ticketMetaByID: ticketMetaByID)
        for digest in coldDigests {
            appendNode(digest)
            for memberID in digest.coveredNodeIDs {
                appendEdge(ExplorationEdge(
                    sourceID: digest.id,
                    targetID: memberID,
                    relation: .covers
                ))
            }
        }

        // 9. 渐进披露阈值、统计文案与确定性图签名
        let rawNodes = nodes.filter { $0.kind != .digest }
        let goalCount = rawNodes.filter { $0.kind == .goal }.count
        let intentCount = rawNodes.filter { $0.kind == .intent }.count
        let factCount = rawNodes.filter { $0.kind == .fact }.count
        let findingCount = rawNodes.filter { $0.kind == .finding }.count
        let inheritedCount = rawNodes.filter { $0.kind == .inherited }.count

        let shouldCompact = (inheritedCount == 0 && intentCount == 0 && factCount == 0 && findingCount == 0 && goalCount <= 3)
        let shouldDefaultExpand = !shouldCompact
        let compactHint: String = goalCount > 0
            ? "探索图谱 · \(goalCount) 项清单待推进（派单或关联历史后自动展开）"
            : "探索图谱 · 暂无清单项（派单或关联历史后自动展开）"

        var statParts: [String] = ["\(rawNodes.count) 节点"]
        if intentCount > 0 { statParts.append("\(intentCount) 轮执行") }
        if inheritedCount > 0 { statParts.append("\(inheritedCount) 处跨任务") }
        if !coldDigests.isEmpty { statParts.append("\(coldDigests.count) 组历史摘要") }
        let statsText = statParts.joined(separator: " · ")

        let signature = Self.computeGraphSignature(nodes: nodes, edges: edges)

        return TaskExplorationGraph(
            focusTaskID: focusTaskID,
            nodes: nodes,
            edges: edges,
            signature: signature,
            shouldDefaultExpand: shouldDefaultExpand,
            compactHint: compactHint,
            statsText: statsText,
            coldDigestCount: coldDigests.count
        )
    }

    // MARK: - Cold-Digest 冷分支识别

    private static func buildColdDigests(
        nodes: [ExplorationNode],
        edges: [ExplorationEdge],
        ticketMetaByID: [Int64: TicketView]
    ) -> [ExplorationNode] {
        let nodeByID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var incoming: [String: [ExplorationEdge]] = [:]
        var outgoing: [String: [ExplorationEdge]] = [:]
        for edge in edges where edge.relation != .covers {
            incoming[edge.targetID, default: []].append(edge)
            outgoing[edge.sourceID, default: []].append(edge)
        }

        // 恒 Hot 集合：origin / goal / finding / inherited / digest + 所有未完结 intent（含全祖先链）
        // + 每条主干上最终交付的现行成功 intent（未被后续返工轮次替代、非失败/停止/放弃）及其直接子 fact
        var hotIDs = Set<String>()
        var activeIntentIDs: [String] = []
        var mainlineDoneIntentIDs: [String] = []
        for node in nodes {
            switch node.kind {
            case .origin, .goal, .finding, .inherited, .digest:
                hotIDs.insert(node.id)
            case .intent:
                let tv = node.ticketID.flatMap { ticketMetaByID[$0] }
                let isOpenTicket = tv?.ticket.isOpen ?? (!node.isReadonly)
                if isOpenTicket || node.isRunning || node.tone == .attention || node.tone == .active {
                    hotIDs.insert(node.id)
                    activeIntentIDs.append(node.id)
                } else {
                    let isDeadEnd = node.tone == .error
                        || tv?.ticket.status == .stopped
                        || tv?.ticket.status == .dropped
                        || tv?.ticket.reportState == .failed
                        || (outgoing[node.id] ?? []).contains(where: \.isRework)
                    if !isDeadEnd {
                        hotIDs.insert(node.id)
                        mainlineDoneIntentIDs.append(node.id)
                    }
                }
            case .fact:
                break
            }
        }

        // 未完结 intent 的全祖先链与直接子 fact 均保持 Hot；现行主干已交付 intent 仅自身与直接子 fact 保持 Hot（不把上游死胡同历史拉回 Hot）
        var ancestorStack = activeIntentIDs
        var visitedAncestors = Set(activeIntentIDs)
        while let curr = ancestorStack.popLast() {
            for edge in incoming[curr] ?? [] {
                hotIDs.insert(edge.sourceID)
                if visitedAncestors.insert(edge.sourceID).inserted {
                    ancestorStack.append(edge.sourceID)
                }
            }
        }
        for iid in activeIntentIDs + mainlineDoneIntentIDs {
            for edge in outgoing[iid] ?? [] {
                if nodeByID[edge.targetID]?.kind == .fact {
                    hotIDs.insert(edge.targetID)
                }
            }
        }

        // 剩余已终结冷节点（仅含已结束 intent 与 fact）
        let coldIDs = Set(nodes.compactMap { node -> String? in
            guard (node.kind == .intent || node.kind == .fact), !hotIDs.contains(node.id) else { return nil }
            return node.id
        })
        guard coldIDs.count >= 2 else { return [] }

        // 在冷节点诱导子图上寻找无向连通块
        var coldUndirected: [String: Set<String>] = Dictionary(uniqueKeysWithValues: coldIDs.map { ($0, []) })
        for edge in edges where edge.relation != .covers {
            if coldIDs.contains(edge.sourceID), coldIDs.contains(edge.targetID) {
                coldUndirected[edge.sourceID, default: []].insert(edge.targetID)
                coldUndirected[edge.targetID, default: []].insert(edge.sourceID)
            }
        }

        var seen = Set<String>()
        var components: [[ExplorationNode]] = []
        for cid in coldIDs.sorted() where !seen.contains(cid) {
            var compIDs: [String] = []
            var queue: [String] = [cid]
            seen.insert(cid)
            var head = 0
            while head < queue.count {
                let u = queue[head]
                head += 1
                compIDs.append(u)
                for v in (coldUndirected[u] ?? []).sorted() where seen.insert(v).inserted {
                    queue.append(v)
                }
            }
            let compNodes = compIDs.compactMap { nodeByID[$0] }.sorted { lhs, rhs in
                let lt = lhs.timestamp ?? 0
                let rt = rhs.timestamp ?? 0
                if lt != rt { return lt < rt }
                return lhs.id < rhs.id
            }
            components.append(compNodes)
        }
        components.sort { ($0.first?.timestamp ?? 0, $0.first?.id ?? "") < ($1.first?.timestamp ?? 0, $1.first?.id ?? "") }

        var digests: [ExplorationNode] = []
        for (idx, comp) in components.enumerated() {
            let intents = comp.filter { $0.kind == .intent }
            let facts = comp.filter { $0.kind == .fact }
            let deadEndRounds = intents.filter { node in
                if node.tone == .error { return true }
                if let tv = node.ticketID.flatMap({ ticketMetaByID[$0] }),
                   tv.ticket.status == .stopped || tv.ticket.status == .dropped || tv.ticket.reportState == .failed {
                    return true
                }
                return (outgoing[node.id] ?? []).contains(where: \.isRework)
            }.count

            guard comp.count >= 3 || deadEndRounds >= 2 else { continue }

            let digestID = "digest:\(idx + 1)"
            let title: String = {
                if !intents.isEmpty && !facts.isEmpty {
                    return "\(intents.count) 轮历史执行与 \(facts.count) 条证据"
                }
                if !intents.isEmpty {
                    return "\(intents.count) 轮历史执行"
                }
                return "\(comp.count) 条历史记录"
            }()
            let summary: String = {
                if deadEndRounds >= 2 {
                    return "含 \(deadEndRounds) 轮已结束的历史返工/失败分支，可点开查看成员或展开还原。"
                }
                let sampleTitles = intents.prefix(2).map(\.title).filter { !$0.isEmpty }
                if !sampleTitles.isEmpty {
                    return compactSnippet(sampleTitles.joined(separator: "；"), limit: 100)
                }
                return "已折叠 \(comp.count) 项已结束执行记录，点击可逐条查阅。"
            }()
            let detail = comp.map { m in
                let tail = m.summary.isEmpty ? m.statusText : m.summary
                return "• [\(m.subBadge.isEmpty ? m.badge : m.subBadge)] \(m.title)" + (tail.isEmpty ? "" : " — \(tail)")
            }.joined(separator: "\n")

            digests.append(ExplorationNode(
                id: digestID,
                kind: .digest,
                badge: ExplorationNodeKind.digest.badgeTitle,
                subBadge: "已折叠 · \(comp.count) 项",
                title: title,
                summary: summary,
                detail: detail,
                statusText: "已折叠",
                tone: .neutral,
                isRunning: false,
                isReadonly: true,
                timestamp: comp.last?.timestamp,
                coveredNodeIDs: comp.map(\.id)
            ))
        }
        return digests
    }

    private static func ticketTone(for tv: TicketView) -> TaskRelationStatusTone {
        switch tv.stage {
        case .person(.failed), .person(.delivery):
            return .error
        case .person:
            return .attention
        case .working(let queued):
            return queued ? .neutral : .active
        case .idle:
            return .neutral
        case .ended(.done):
            return .positive
        case .ended:
            return tv.ticket.reportState == .failed ? .error : .neutral
        }
    }

    private static func compactSnippet(_ raw: String, limit: Int) -> String {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        return collapsed.count > limit ? String(collapsed.prefix(limit)) + "…" : collapsed
    }

    private static func formatDay(_ ts: Double) -> String {
        let d = Date(timeIntervalSince1970: ts)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    private static func computeGraphSignature(nodes: [ExplorationNode], edges: [ExplorationEdge]) -> String {
        var payload: [String] = []
        payload.reserveCapacity(nodes.count + edges.count)
        for n in nodes.sorted(by: { $0.id < $1.id }) {
            payload.append("N|\(n.id)|\(n.kind.rawValue)|\(n.statusText)|\(n.tone.rawValue)|\(n.isRunning ? 1 : 0)|\(n.itemDone == true ? 1 : 0)|\(n.title)|\(n.summary)|\(n.coveredNodeIDs.joined(separator: ","))")
        }
        for e in edges.sorted(by: { $0.id < $1.id }) {
            payload.append("E|\(e.id)|\(e.sourceID)->\(e.targetID)|\(e.relation.rawValue)|\(e.isRunning ? 1 : 0)|\(e.isRework ? 1 : 0)|\(e.label)")
        }
        let digest = SHA256.hash(data: Data(payload.joined(separator: "\n").utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}
