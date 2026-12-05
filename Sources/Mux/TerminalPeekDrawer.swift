import AppKit
import SwiftUI
import SuperagentCore
import TmuxKit

/// 停靠在右侧主内容区底部的原位终端窥视抽屉：
/// 让用户在不离开「我的工作」或工具面板的前提下，按需拉开查看执行终端实时画面，随时一键收起或切全屏。
struct TerminalPeekDrawer: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let sessionName: String

    @AppStorage("peekTerminalHeight") private var persistedHeight: Double = 320.0
    @State private var liveHeight: Double?

    private let minHeight: Double = 220.0
    private let maxHeight: Double = 540.0

    private var clampedHeight: CGFloat {
        CGFloat(min(max(liveHeight ?? persistedHeight, minHeight), maxHeight))
    }

    /// 仅当工具面板占住主内容区（即 `TerminalAreaView` 未挂载）时才允许挂载终端视图。
    private var isToolPaneActive: Bool {
        appModel.worklistSelected
            || appModel.skillsSelected
            || appModel.claudeMdSelected
            || appModel.tunnelsSelected
            || appModel.axisSelected
            || appModel.labSelected
            || appModel.superagentSelected
    }

    /// 当前是否仍处于有效的原位窥视态；一旦收起或切全屏，第 0 帧立即卸下 `TerminalContent`，防止退场动画争抢单实例 `NSView`。
    private var isActivelyPeeking: Bool {
        guard isToolPaneActive,
              let active = appModel.peekingSessionName?.trimmingCharacters(in: .whitespacesAndNewlines),
              active == sessionName else { return false }
        if appModel.isEmbeddedRouterVisible && AppModel.isRouterSessionName(sessionName) {
            return false
        }
        return true
    }

    private var resolvedConnection: ConnectionSession? {
        appModel.localConnection(named: sessionName)
    }

    private var hasLiveSession: Bool {
        appModel.hasLiveLocalTmuxSession(sessionName)
    }

    private var ticketView: TicketView? {
        if let conn = resolvedConnection, let tv = appModel.ticket(for: conn) {
            return tv
        }
        return appModel.superagent.ticket(forSession: sessionName)
    }

    private var peekableSessions: [(sessionName: String, label: String)] {
        Self.buildPeekableSessions(appModel: appModel, currentSession: sessionName)
    }

    private var hasModalSheet: Bool {
        appModel.inspectingTicket != nil
            || appModel.ticketFeedback != nil
            || appModel.taskFeedback != nil
            || appModel.isShowingSearch
            || appModel.isShowingQuickSwitch
            || appModel.isShowingNewSession
            || appModel.historyViewer != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            PeekResizeDivider(
                persistedHeight: $persistedHeight,
                liveHeight: $liveHeight,
                minHeight: minHeight,
                maxHeight: maxHeight
            )

            headerBar

            Hairline()

            terminalBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.terminalBackground)
        }
        .frame(maxWidth: .infinity)
        .frame(height: clampedHeight)
        .background(Theme.terminalBackground)
        .onExitCommand {
            appModel.closePeekTerminal()
        }
        .onAppear {
            ensurePeekSessionAttachedIfNeeded()
        }
        .onChange(of: sessionName) { _, _ in
            ensurePeekSessionAttachedIfNeeded()
        }
        .task(id: sessionName) {
            _ = await appModel.refreshLiveLocalSessions()
            ensurePeekSessionAttachedIfNeeded()
        }
    }

    // MARK: - 顶部紧凑纸面标题栏（34pt）

    private var headerBar: some View {
        let conn = resolvedConnection
        let tv = ticketView
        let sessions = peekableSessions

        return HStack(alignment: .center, spacing: Theme.Space.sm) {
            Circle()
                .fill(statusDotColor(conn: conn, ticketView: tv))
                .frame(width: 7, height: 7)
                .help(statusHelp(conn: conn))
                .accessibilityLabel(statusHelp(conn: conn))

            if sessions.count > 1 {
                Menu {
                    ForEach(sessions, id: \.sessionName) { item in
                        Button {
                            switchPeekSession(to: item.sessionName)
                        } label: {
                            if item.sessionName == sessionName {
                                Label(item.label, systemImage: "checkmark")
                            } else {
                                Text(item.label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(sessionName)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                }
                .menuStyle(.button)
                .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                .menuIndicator(.hidden)
                .help("切换原位窥视终端（共 \(sessions.count) 个会话）")
                .accessibilityLabel("切换窥视终端，当前 \(sessionName)")
            } else {
                Text(sessionName)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .help("会话：\(sessionName)")
            }

            if let tv {
                let tk = tv.ticket
                let needsPerson = tv.stage.needsPerson != nil
                Button {
                    appModel.inspectingTicket = .init(ticketID: tk.id)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tv.stage.symbol)
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("工单 #\(tk.id) · \(tv.stage.label)")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(needsPerson ? tv.stage.tint : Theme.textSecondary)
                    .padding(.horizontal, 7)
                    .frame(height: 21)
                    .background(
                        needsPerson ? tv.stage.tint.opacity(0.12) : Theme.surface,
                        in: RoundedRectangle(cornerRadius: 5)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(needsPerson ? tv.stage.tint.opacity(0.28) : Theme.border, lineWidth: 1)
                    )
                }
                .buttonStyle(PaperPressButtonStyle(cornerRadius: 5))
                .help("打开工单 #\(tk.id) 实况与归档面板")

                if let taskID = tk.taskID {
                    Button {
                        appModel.openWorklist(task: taskID)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "list.bullet.clipboard")
                                .font(.system(size: 9.5))
                            Text("A-\(taskID)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                        }
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 6)
                        .frame(height: 21)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
                    }
                    .buttonStyle(PaperPressButtonStyle(cornerRadius: 5))
                    .help("打开任务 A-\(taskID)")
                }
            }

            Spacer(minLength: Theme.Space.md)

            HStack(alignment: .center, spacing: Theme.Space.xs) {
                if let tv, tv.ticket.isOpen {
                    let tk = tv.ticket
                    let sa = appModel.superagent
                    if tv.stage == .person(.review) {
                        Button("重试") {
                            sa.retry(tk.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("重新让工单 #\(tk.id) 检查并运行一轮")

                        Button("打回…") {
                            appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tk.id, kind: .reject)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("打回工单 #\(tk.id) 并附修改意见")

                        let isMerging = sa.merging.contains(tk.id)
                        Button(isMerging ? "合并中…" : "通过") {
                            sa.approve(tk.id)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isMerging)
                        .help(tk.branch.isEmpty ? "结单" : "把 \(tk.branch) 合并进主仓库当前分支，然后结单")
                    } else {
                        if tv.stage == .person(.answer) {
                            Button("回答…") {
                                appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tk.id, kind: .answer)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .help("回答工单 #\(tk.id) 的问题")
                        }

                        Button("补充…") {
                            appModel.ticketFeedback = TicketFeedbackRequest(ticketID: tk.id, kind: .add)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("向工单 #\(tk.id) 发送补充说明")

                        Button("重试") {
                            sa.retry(tk.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("重新驱动工单 #\(tk.id) 执行")
                    }
                }

                Button {
                    appModel.activateSessionFullScreen(sessionName)
                } label: {
                    Label("全屏视图", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!hasLiveSession)
                .help("切换到全屏终端视图")

                closeButton
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .frame(maxWidth: .infinity)
        .background(Theme.chrome)
    }

    @ViewBuilder
    private var closeButton: some View {
        if hasModalSheet {
            Button {
                appModel.closePeekTerminal()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                    Text("收起")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
            }
            .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
            .help("收起 (Esc)")
            .accessibilityLabel("收起终端窥视窗")
        } else {
            Button {
                appModel.closePeekTerminal()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                    Text("收起 (Esc)")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
            }
            .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
            .keyboardShortcut(.escape, modifiers: [])
            .help("收起终端窥视窗 (Esc)")
            .accessibilityLabel("收起终端窥视窗")
        }
    }

    // MARK: - 下方固定深色终端主体（严格单父视图守卫）

    @ViewBuilder
    private var terminalBody: some View {
        if !isActivelyPeeking {
            Color.clear
        } else if let conn = resolvedConnection,
                  !conn.isEnded,
                  hasLiveSession,
                  canMountTerminal(conn) {
            TerminalContent(conn: conn)
                .id(conn.id)
        } else {
            endedPlaceholder
        }
    }

    private func canMountTerminal(_ conn: ConnectionSession) -> Bool {
        guard isActivelyPeeking else { return false }
        if appModel.isEmbeddedRouterVisible && appModel.isRouterConnection(conn) {
            return false
        }
        return true
    }

    private var endedPlaceholder: some View {
        VStack(spacing: Theme.Space.md) {
            Image(systemName: "terminal")
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(Theme.terminalForeground.opacity(0.45))
            Text("会话已结束")
                .font(Theme.Font.headerTitle)
                .foregroundStyle(Theme.terminalForeground.opacity(0.88))
            Text("该终端会话已关闭。若这是工单终端，可在工单面板查看保存的执行摘要与输出快照。")
                .font(.system(size: 12))
                .foregroundStyle(Theme.terminalForeground.opacity(0.55))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if let tv = ticketView {
                Button("查看工单 #\(tv.id) 记录") {
                    appModel.inspectingTicket = .init(ticketID: tv.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.terminalBackground)
    }

    // MARK: - 连接与状态辅助

    /// 汇总可在抽屉内快速切换的本地在线终端会话（纯内存 O(1) 判活，零子进程调用）。
    @MainActor
    static func buildPeekableSessions(
        appModel: AppModel,
        currentSession: String
    ) -> [(sessionName: String, label: String)] {
        let current = currentSession.trimmingCharacters(in: .whitespacesAndNewlines)
        let sa = appModel.superagent
        let hideRouter = appModel.isEmbeddedRouterVisible

        func sessionLabel(for name: String) -> String {
            if let tv = sa.openTickets.first(where: { $0.ticket.session == name && $0.stage.needsPerson != nil })
                ?? sa.openTickets.first(where: { $0.ticket.session == name }) {
                let rawTitle = tv.ticket.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let shortTitle = rawTitle.count > 18 ? String(rawTitle.prefix(18)) + "…" : rawTitle
                if shortTitle.isEmpty {
                    return "\(name) · 工单 #\(tv.id)（\(tv.stage.label)）"
                }
                return "\(name) · 工单 #\(tv.id) \(shortTitle)（\(tv.stage.label)）"
            }
            if sa.agentSessions.contains(name) {
                return "角色 · \(name)"
            }
            if name == sa.routerSession || AppModel.isRouterSessionName(name) {
                return name == "主管" ? "主管终端" : "主管终端 · \(name)"
            }
            if let conn = appModel.localConnection(named: name) {
                let title = conn.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return (!title.isEmpty && title != name) ? "\(title)（\(name)）" : name
            }
            return appModel.hasLiveLocalTmuxSession(name) ? name : "\(name)（已结束）"
        }

        var seen = Set<String>()
        var result: [(sessionName: String, label: String)] = []

        func appendIfLive(_ rawName: String) {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !seen.contains(name) else { return }
            if hideRouter && (name == sa.routerSession || AppModel.isRouterSessionName(name)) {
                return
            }
            guard appModel.hasLiveLocalTmuxSession(name) else { return }
            seen.insert(name)
            result.append((sessionName: name, label: sessionLabel(for: name)))
        }

        for tv in sa.openTickets where tv.stage.needsPerson != nil {
            appendIfLive(tv.ticket.session)
        }
        for tv in sa.openTickets where tv.stage.needsPerson == nil {
            appendIfLive(tv.ticket.session)
        }
        for roleSession in sa.agentSessions.sorted() {
            appendIfLive(roleSession)
        }
        if !hideRouter, let router = sa.routerSession {
            appendIfLive(router)
        }
        for conn in appModel.connections where conn.host == nil && !conn.isEnded {
            appendIfLive(conn.controller.connection.sessionName)
        }

        if !current.isEmpty,
           !seen.contains(current),
           !(hideRouter && (current == sa.routerSession || AppModel.isRouterSessionName(current))) {
            seen.insert(current)
            result.insert((sessionName: current, label: sessionLabel(for: current)), at: 0)
        }

        return result
    }

    private func switchPeekSession(to target: String) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != sessionName else { return }
        if appModel.worklistSelected {
            appModel.peekTerminal(sessionName: trimmed)
        } else {
            let isSupervisor = AppModel.isRouterSessionName(trimmed)
            if appModel.localConnection(named: trimmed) == nil {
                appModel.adoptSuperagentSession(trimmed, isRouter: isSupervisor)
            }
            appModel.peekingSessionName = trimmed
            if let conn = appModel.localConnection(named: trimmed) {
                for c in appModel.connections {
                    if c.id == conn.id { c.markViewed() } else { c.resignViewing() }
                }
                appModel.ensureConnected(conn.id)
            }
        }
    }

    private func ensurePeekSessionAttachedIfNeeded() {
        guard isActivelyPeeking, hasLiveSession else { return }
        if resolvedConnection == nil {
            let isSupervisor = AppModel.isRouterSessionName(sessionName)
            appModel.adoptSuperagentSession(sessionName, isRouter: isSupervisor)
        }
        guard let conn = resolvedConnection, canMountTerminal(conn) else { return }
        conn.markViewed()
        appModel.ensureConnected(conn.id)
    }

    private func statusDotColor(conn: ConnectionSession?, ticketView: TicketView?) -> Color {
        guard let conn, !conn.isEnded, hasLiveSession else {
            return Theme.Status.neutral
        }
        if conn.needsAttention || ticketView?.stage.needsPerson != nil {
            return Theme.Status.attention
        }
        switch TerminalStatus.of(conn) {
        case .failed:
            return Theme.Status.error
        case .connecting, .reconnecting:
            return Theme.Status.pending
        case .dormant, .ended:
            return Theme.Status.neutral
        case .connected:
            return appModel.isWorking(conn) ? Theme.Status.positive : Theme.Status.positive.opacity(0.85)
        }
    }

    private func statusHelp(conn: ConnectionSession?) -> String {
        guard let conn, !conn.isEnded, hasLiveSession else {
            return "会话已结束"
        }
        return TerminalStatus.of(conn).label
    }
}

/// 窥视抽屉顶部可拖拽高度分割条：拖动期间禁用隐式动画零卡顿，松手一次性持久化到 `@AppStorage`。
private struct PeekResizeDivider: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var persistedHeight: Double
    @Binding var liveHeight: Double?
    let minHeight: Double
    let maxHeight: Double

    @State private var dragStartHeight: Double?
    @State private var hovering = false
    @State private var cursorPushed = false

    private var active: Bool { hovering || dragStartHeight != nil }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Theme.border)
                .frame(height: 1)
            Rectangle()
                .fill(Theme.brand.opacity(active ? 0.32 : 0))
                .frame(height: 2)
                .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: active)
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Theme.brand.opacity(active ? 0.55 : 0))
                .frame(width: 28, height: 3)
                .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: active)
        }
        .frame(height: 1)
        .frame(maxWidth: .infinity)
        .overlay(
            Rectangle()
                .fill(Color.clear)
                .frame(height: 8)
                .contentShape(Rectangle())
                .onHover { inside in
                    hovering = inside
                    if inside && !cursorPushed {
                        NSCursor.resizeUpDown.push()
                        cursorPushed = true
                    } else if !inside && cursorPushed {
                        NSCursor.pop()
                        cursorPushed = false
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { value in
                            let base = dragStartHeight ?? persistedHeight
                            if dragStartHeight == nil { dragStartHeight = base }
                            let proposed = min(max(base - Double(value.translation.height), minHeight), maxHeight)
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) { liveHeight = proposed }
                        }
                        .onEnded { _ in
                            let final = liveHeight ?? persistedHeight
                            persistedHeight = min(max(final, minHeight), maxHeight)
                            liveHeight = nil
                            dragStartHeight = nil
                        }
                )
        )
        .onDisappear {
            if cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
        }
        .accessibilityHidden(true)
    }
}
