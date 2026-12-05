import Foundation
import SuperagentCore
import TmuxKit

/// AppModel ↔ SuperagentRuntime：执行终端出现在侧栏「工单」分组里、常驻角色的终端在「角色」分组里（不抢焦点），
/// 主管终端固定在顶部；
/// 人正在打字的终端不往里打字；进入「需要你」时发系统通知。
extension AppModel {
    /// 工单终端自动归入的分组名。
    static let ticketGroupName = "工单"
    /// 常驻角色（助理等）的终端归入的分组名。
    static let agentGroupName = "角色"
    static let routerDirKey = "superagent.routerDir"

    func startSuperagent() {
        superagent.onSessionCreated = { [weak self] name, isRouter in self?.adoptSuperagentSession(name, isRouter: isRouter) }
        superagent.userTypedRecently = { [weak self] session in
            guard let conn = self?.localConnection(named: session), let at = conn.lastUserInputAt else { return false }
            return Date().timeIntervalSince(at) < 20
        }
        superagent.autoHealRouterDirectory = { [weak self] in
            self?.routerDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        }
        superagent.postNotification = { title, body, task in NotificationManager.superagent(title: title, body: body, task: task) }
        superagent.start()
    }

    /// The local terminal for a tmux session name.
    func localConnection(named name: String) -> ConnectionSession? {
        connections.first { $0.host == nil && $0.controller.connection.sessionName == name }
    }

    /// The「主管」terminal, if it's open.
    var routerConnection: ConnectionSession? {
        superagent.routerSession.flatMap { localConnection(named: $0) }
    }

    /// A ticket terminal's ticket (nil for ordinary terminals).
    func ticket(for conn: ConnectionSession) -> TicketView? {
        guard conn.host == nil else { return nil }
        return superagent.ticket(forSession: conn.controller.connection.sessionName)
    }

    /// 新的执行 / 主管终端：作为休眠行加入侧栏（选中时才 attach），执行终端放进「工单」分组，
    /// 常驻角色的终端放进「角色」分组。若同名旧连接已断开或报错，则先清理再重建，绝不复用死连接。
    func adoptSuperagentSession(_ name: String, isRouter: Bool) {
        activity.noteSessionAlive(name)
        superagent.noteSessionAlive(name)
        let conn: ConnectionSession
        if let existing = localConnection(named: name) {
            if existing.isEnded || existing.connectError != nil {
                if !existing.stableID.isEmpty {
                    sessionStore.remove(tfaID: existing.stableID)
                }
                existing.disconnect()
                connections.removeAll { $0.id == existing.id }
                guard let made = openDiscovered(sessionName: name) else { return }
                conn = made
            } else {
                conn = existing
            }
        } else {
            guard let made = openDiscovered(sessionName: name) else { return }
            conn = made
        }
        guard !isRouter, group(for: conn) == nil else { return }
        let hostKey = HostTarget.local.persistKey
        let groupName = superagent.agentSessions.contains(name) ? Self.agentGroupName : Self.ticketGroupName
        if !groups.contains(where: { $0.name == groupName && $0.hostKey == hostKey }) {
            groups.append(TerminalGroup(name: groupName, hostKey: hostKey))
        }
        if let g = groups.first(where: { $0.name == groupName && $0.hostKey == hostKey }) { assign(conn, toGroup: g.id) }
    }

    /// 主管终端的目录（`tfa route accept` 默认的工单目录）。没设过时：选中的工作区项目 → 当前终端所在的
    /// 目录（不是家目录时）→ 家目录。家目录不能开工单，主管会用 `tfa read projects` 按名字找项目。
    var routerDirectory: String {
        get {
            if let saved = UserDefaults.standard.string(forKey: Self.routerDirKey) { return saved }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            if let project = WorkspaceStore.shared.selected?.path, !project.isEmpty { return project }
            if let cwd = selectedConnection?.currentPath, cwd != home, ticket(for: selectedConnection!) == nil { return cwd }
            return home
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.routerDirKey) }
    }

    /// 确保内嵌主管实时终端健康就绪：清理任何死掉/出错的旧连接，并在后台按需无感重连/重拉 Agent。
    @MainActor
    func ensureRouterReady() {
        let dir = routerDirectory
        if let dead = routerConnection, dead.isEnded || dead.connectError != nil {
            if !dead.stableID.isEmpty {
                sessionStore.remove(tfaID: dead.stableID)
            }
            dead.disconnect()
            connections.removeAll { $0.id == dead.id }
        }
        for stale in connections where isRouterConnection(stale) && (stale.isEnded || stale.connectError != nil) {
            if !stale.stableID.isEmpty {
                sessionStore.remove(tfaID: stale.stableID)
            }
            stale.disconnect()
            connections.removeAll { $0.id == stale.id }
        }
        syncEmbeddedRouterViewing()
        Task { @MainActor in
            guard let name = await superagent.openRouter(dir: dir, forceRetype: true) else { return }
            adoptSuperagentSession(name, isRouter: true)
            syncEmbeddedRouterViewing()
        }
    }

    /// 带 3 秒防抖冷却的主管断线自愈调度：真断线延迟 0.6s 原地无感重连，防止极端配置异常下死循环。
    @MainActor
    func scheduleRouterAutoHeal() {
        let now = Date()
        guard now.timeIntervalSince(lastRouterAutoHealAt) >= 3 else { return }
        lastRouterAutoHealAt = now
        routerAutoHealTask?.cancel()
        routerAutoHealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.isEmbeddedRouterVisible, self.superagent.setupError == nil else { return }
            self.ensureRouterReady()
        }
    }

    /// 打开主管终端（没有就建一个；里面的 Agent 退出了就重新启动）。
    /// 「我的工作」可用时直接切入顶部「主管」实时终端页，不再脱离「我的工作」；仅在回退模式使用 `activateTerminal`。
    func openRouter() {
        if worklistAvailable {
            clearToolPanes()
            worklistSelected = true
            worklistShowsSettings = false
            worklistTaskID = nil
            worklistTab = .router
            ensureRouterReady()
            return
        }
        let dir = routerDirectory
        if let conn = routerConnection { activateTerminal(conn.id) }
        Task { @MainActor in
            guard let name = await superagent.openRouter(dir: dir, forceRetype: true) else { return }
            adoptSuperagentSession(name, isRouter: true)
            if let conn = localConnection(named: name) { activateTerminal(conn.id) }
        }
    }

    /// 重启主管终端：关掉旧的主管会话并用当前设置的执行与主管 Agent（如 Antigravity）重新启动。
    /// 若已在「我的工作」内则保持当前标签不强跳（在「清单」页静默重启，在「主管」页原地重连）；若不在则切入「我的工作 · 主管」。
    func restartRouter() {
        let dir = routerDirectory
        if let old = routerConnection {
            sessionStore.remove(tfaID: old.stableID)
            old.disconnect()
            connections.removeAll { $0.id == old.id }
        }
        Task { @MainActor in
            guard let name = await superagent.restartRouter(dir: dir) else { return }
            adoptSuperagentSession(name, isRouter: true)
            if worklistAvailable {
                if !worklistSelected {
                    openWorklist()
                    worklistTab = .router
                }
                syncEmbeddedRouterViewing()
            } else if let conn = localConnection(named: name) {
                activateTerminal(conn.id)
            }
        }
    }

    /// 第 2 期事件源：普通终端（不是工单 / 主管终端）里长命令失败或 agent 请求关注 → 推断候选，
    /// 交给主管按规则研判。规则关闭或没有启用的规则时引擎直接丢弃（不打扰主管）。
    func superagentTerminalEvent(_ conn: ConnectionSession, _ what: String) {
        guard conn.host == nil, ticket(for: conn) == nil, conn.id != routerConnection?.id,
              superagent.mode != .off, superagent.rules.contains(where: \.enabled) else { return }
        let name = conn.controller.connection.sessionName
        let repo = conn.currentPath ?? ""
        superagent.terminalEvent(session: name, title: conn.title, what: what, repo: repo)
    }

    /// 后台异步刷新本地存活 tmux 会话集合（供抽屉、归档面板、新建会话弹窗挂载时无阻塞校准）。
    @discardableResult
    func refreshLiveLocalSessions() async -> Set<String> {
        let live = await Task.detached(priority: .userInitiated) {
            Set(TmuxServer.listLocalSessions())
        }.value
        activity.seedLiveSessions(live)
        superagent.seedLiveLocalSessions(live)
        return live
    }

    /// 判断某个本地 tmux 会话此刻是否在线（100% O(1) 纯内存读取，绝不在 SwiftUI `View.body` / 主线程布局内 fork 子进程）。
    func hasLiveLocalTmuxSession(_ sessionName: String) -> Bool {
        let trimmed = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let conn = localConnection(named: trimmed) {
            if conn.state.connected { return true }
            if conn.isEnded { return false }
        }
        if activity.liveSessions.contains(trimmed) || superagent.liveLocalSessions.contains(trimmed) {
            return true
        }
        if superagent.routerSession == trimmed || superagent.agentSessions.contains(trimmed) {
            return true
        }
        return false
    }

    /// 原位打开底部终端窥视抽屉（不离开「我的工作」或当前任务卡）。
    func peekTerminal(sessionName: String) {
        let trimmed = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if hasLiveLocalTmuxSession(trimmed) {
            openPeekTerminalConfirmed(trimmed)
            return
        }
        Task { @MainActor in
            let live = await self.refreshLiveLocalSessions()
            guard live.contains(trimmed) else { return }
            self.openPeekTerminalConfirmed(trimmed)
        }
    }

    private func openPeekTerminalConfirmed(_ trimmed: String) {
        let isRouter = Self.isRouterSessionName(trimmed)
        if isRouter && isEmbeddedRouterVisible { return }
        if localConnection(named: trimmed) == nil {
            adoptSuperagentSession(trimmed, isRouter: isRouter)
        }
        if !worklistSelected {
            if let conn = localConnection(named: trimmed) {
                activateTerminal(conn.id)
            }
            return
        }
        peekingSessionName = trimmed
        syncEmbeddedRouterViewing()
    }

    /// 关闭原位终端窥视抽屉并释放终端键盘焦点。
    func closePeekTerminal() {
        guard peekingSessionName != nil else { return }
        peekingSessionName = nil
        syncEmbeddedRouterViewing()
    }

    /// 显式全屏切入某个本地 tmux 会话的终端视图（仅在用户主动点「全屏打开终端」时调用）。
    func activateSessionFullScreen(_ sessionName: String) {
        let trimmed = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if hasLiveLocalTmuxSession(trimmed) {
            openSessionFullScreenConfirmed(trimmed)
            return
        }
        Task { @MainActor in
            let live = await self.refreshLiveLocalSessions()
            guard live.contains(trimmed) else { return }
            self.openSessionFullScreenConfirmed(trimmed)
        }
    }

    private func openSessionFullScreenConfirmed(_ trimmed: String) {
        peekingSessionName = nil
        let isRouter = Self.isRouterSessionName(trimmed)
        if localConnection(named: trimmed) == nil {
            adoptSuperagentSession(trimmed, isRouter: isRouter)
        }
        if let conn = localConnection(named: trimmed) {
            activateTerminal(conn.id)
        }
    }

    /// 查看工单详情（以「我的工作」为中心）：
    /// - 默认（`forceTerminal == false`）一律打开纸面化的「工单实况与归档面板」，绝不把用户强行踢出当前任务卡跳进黑底终端；
    /// - `forceTerminal == true` 时：若当前在「我的工作」内则滑出原位终端窥视抽屉（保留上下文），否则切到该终端。
    func goToTicket(_ id: Int64, forceTerminal: Bool = false) {
        let resolved = superagent.views.first(where: { $0.id == id }) ?? (try? superagent.engine?.view(id))
        guard let v = resolved else { return }
        if !forceTerminal {
            inspectingTicket = TicketArchiveRequest(ticketID: id)
            return
        }

        let session = v.ticket.session.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !session.isEmpty else {
            inspectingTicket = TicketArchiveRequest(ticketID: id)
            return
        }
        if hasLiveLocalTmuxSession(session) {
            if worklistSelected {
                openPeekTerminalConfirmed(session)
            } else {
                openSessionFullScreenConfirmed(session)
            }
            return
        }
        Task { @MainActor in
            let live = await self.refreshLiveLocalSessions()
            guard live.contains(session) else {
                self.inspectingTicket = TicketArchiveRequest(ticketID: id)
                return
            }
            if self.worklistSelected {
                self.openPeekTerminalConfirmed(session)
            } else {
                self.openSessionFullScreenConfirmed(session)
            }
        }
    }
}
