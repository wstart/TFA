import CryptoKit
import Foundation
import SuperagentCore

// 内置《我的工作》远程 Web 工作台业务 API 路由器（`WebWorkbenchAPI.swift`）：
// - 所有写操作除 `/api/auth/verify` 外强制校验会话 Cookie + `X-TFA-CSRF`；
// - 所有引擎/运行时访问切 `@MainActor`，耗时 `git diff` / `tmux capture-pane` / `tmux send-keys` 全部在后台 `Task.detached` 执行，零卡主线程；
// - 复用 `TaskExplorationGraph` 导出与 `TFA-Org` 同构的探索图谱 JSON；
// - 展示文案严禁出现任何内部英文黑话，全部使用自然中文。

@MainActor
final class WebWorkbenchAPI {
    weak var appModel: AppModel?
    let auth: WebWorkbenchAuthenticator

    init(appModel: AppModel, auth: WebWorkbenchAuthenticator) {
        self.appModel = appModel
        self.auth = auth
    }

    nonisolated func handle(_ req: WebHTTPRequest) async -> WebHTTPResponse {
        // 1. 签名入口链接 `/?k=<entryToken>`：写入门禁 Cookie 并 302 重定向到 `/`，隐藏地址栏里的敏感门禁串
        if req.method == "GET", !req.path.hasPrefix("/api/"), let gate = req.query["k"], !gate.isEmpty {
            var headers: [(String, String)] = [
                ("Location", "/"),
                ("Cache-Control", "no-store"),
            ]
            if let gateCookie = auth.makeGateCookieHeader(entryToken: gate) {
                headers.insert(gateCookie, at: 0)
            }
            return WebHTTPResponse(status: 302, headers: headers, body: Data())
        }

        // 2. 无需登录的鉴权路由
        if req.method == "GET", req.path == "/api/auth/status" {
            return handleAuthStatus(req)
        }
        if req.method == "POST", req.path == "/api/auth/verify" {
            return handleAuthVerify(req)
        }

        guard req.path.hasPrefix("/api/") else {
            return WebHTTPResponse.error("not_found", "页面不存在", status: 404)
        }

        // 3. 统一会话与 CSRF 守卫
        guard auth.isAuthenticated(req) else {
            return WebHTTPResponse.error("unauthorized", "请先完成 2FA 动态码验证", status: 401)
        }
        if req.method != "GET" && req.method != "HEAD" {
            guard auth.verifyCSRF(req) else {
                return WebHTTPResponse.error("invalid_csrf", "安全校验令牌已过期，请刷新页面重试", status: 403)
            }
        }

        if req.method == "POST", req.path == "/api/auth/logout" {
            return WebHTTPResponse.json(["ok": true], status: 200, extraHeaders: auth.clearSessionHeaders())
        }

        // 4. 分发业务路由
        let segments = req.path.split(separator: "/").map(String.init)
        guard segments.first == "api" else {
            return WebHTTPResponse.error("not_found", "接口不存在", status: 404)
        }
        let sub = Array(segments.dropFirst())

        switch (req.method, sub.count, sub.first ?? "") {
        // MARK: 全量快照
        case ("GET", 1, "snapshot"):
            return await handleSnapshot(req)

        // MARK: 任务与工单路由
        case ("GET", 2, "tasks"):
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleTaskDetail(id)

        case ("GET", 3, "tasks") where sub[2] == "exploration-graph":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleTaskExplorationGraph(id)

        case ("GET", 3, "tasks") where sub[2] == "diff":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            let ticketParam = req.query["ticket"].flatMap(Int64.init)
            return await handleTaskDiff(taskID: id, ticketID: ticketParam)

        case ("POST", 2, "tasks") where sub[1] == "suggest":
            return await handleTaskSuggest(req)

        case ("POST", 1, "tasks"):
            return await handleCreateTask(req)

        case ("POST", 3, "tasks") where sub[2] == "update":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleUpdateTask(id, req: req)

        case ("POST", 3, "tasks") where sub[2] == "assign":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleAssignTask(id, req: req)

        case ("POST", 3, "tasks") where sub[2] == "items":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleAddItems(id, req: req)

        case ("POST", 5, "tasks") where sub[2] == "items" && sub[4] == "toggle":
            guard let id = Int64(sub[1]), let ord = Int(sub[3]) else {
                return WebHTTPResponse.error("bad_request", "无效的任务或清单项编号", status: 400)
            }
            return await handleToggleItem(taskID: id, ord: ord, req: req)

        case ("POST", 5, "tasks") where sub[2] == "items" && sub[4] == "edit":
            guard let id = Int64(sub[1]), let ord = Int(sub[3]) else {
                return WebHTTPResponse.error("bad_request", "无效的任务或清单项编号", status: 400)
            }
            return await handleEditItem(taskID: id, ord: ord, req: req)

        case ("POST", 5, "tasks") where sub[2] == "items" && sub[4] == "delete":
            guard let id = Int64(sub[1]), let ord = Int(sub[3]) else {
                return WebHTTPResponse.error("bad_request", "无效的任务或清单项编号", status: 400)
            }
            return await handleDeleteItem(taskID: id, ord: ord)

        case ("POST", 3, "tasks") where sub[2] == "approve":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleApproveTask(id)

        case ("POST", 3, "tasks") where sub[2] == "reject":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleRejectTask(id, req: req)

        case ("POST", 3, "tasks") where sub[2] == "cancel":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleCancelTask(id)

        case ("POST", 3, "tasks") where sub[2] == "drop":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleDropTask(id)

        case ("POST", 3, "tasks") where sub[2] == "retry":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleRetryTask(id, req: req)

        case ("POST", 3, "tasks") where sub[2] == "claim":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleClaimTask(id)

        case ("POST", 3, "tasks") where sub[2] == "knowledge-links":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的任务编号", status: 400) }
            return await handleTaskKnowledgeLinks(id, req: req)

        case ("POST", 3, "tickets") where sub[2] == "action":
            guard let tid = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的工单编号", status: 400) }
            return await handleTicketAction(tid, req: req)

        // MARK: 主管与工单双模终端路由
        case ("GET", 1, "terminals"):
            return await handleListTerminals()

        case ("GET", 2, "terminals") where sub[1] == "screen":
            let target = (req.query["target"] ?? "router").trimmingCharacters(in: .whitespacesAndNewlines)
            return await handleTerminalScreen(target: target.isEmpty ? "router" : target)

        case ("POST", 2, "terminals") where sub[1] == "input":
            return await handleTerminalInput(req)

        case ("POST", 2, "input") where sub[1] == "upload":
            return handleInputUpload(req)

        case ("GET", 2, "router") where sub[1] == "live":
            return await handleRouterLive()

        case ("POST", 2, "router") where sub[1] == "send":
            return await handleRouterSend(req)

        case ("POST", 2, "router") where sub[1] == "cancel":
            return await handleRouterCancel()

        case ("POST", 2, "router") where sub[1] == "dismiss-reply":
            return await handleRouterDismissReply()

        case ("POST", 2, "router") where sub[1] == "promote-reply":
            return await handleRouterPromoteReply(req)

        case ("POST", 2, "router") where sub[1] == "restart":
            return await handleRouterRestart()

        // MARK: 知识库路由
        case ("POST", 1, "knowledge"):
            return await handleSaveKnowledge(req)

        case ("POST", 2, "knowledge") where sub[1] == "backfill":
            return await handleBackfillKnowledge()

        case ("POST", 3, "knowledge") where sub[2] == "pin":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的知识卡编号", status: 400) }
            return await handlePinKnowledge(id, req: req)

        case ("POST", 3, "knowledge") where sub[2] == "archive":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的知识卡编号", status: 400) }
            return await handleArchiveKnowledge(id, req: req)

        case ("POST", 3, "knowledge") where sub[2] == "refine":
            guard let id = Int64(sub[1]) else { return WebHTTPResponse.error("bad_request", "无效的知识卡编号", status: 400) }
            return await handleRefineKnowledge(id)

        default:
            return WebHTTPResponse.error("not_found", "未找到对应接口：\(req.method) \(req.path)", status: 404)
        }
    }

    // MARK: - 鉴权接口

    private nonisolated func handleAuthStatus(_ req: WebHTTPRequest) -> WebHTTPResponse {
        let authenticated = auth.isAuthenticated(req)
        let hasGate = auth.hasValidGate(req)
        let csrf: Any = auth.csrfToken(for: req) ?? NSNull()
        let machine = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return WebHTTPResponse.json([
            "authenticated": authenticated,
            "has_gate": hasGate,
            "csrf_token": csrf,
            "machine_name": machine,
        ])
    }

    private nonisolated func handleAuthVerify(_ req: WebHTTPRequest) -> WebHTTPResponse {
        let obj = Self.parseJSONObject(req.body)
        let rawGate = Self.stringValue(obj["gate_token"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = Self.stringValue(obj["code"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trustDevice = Self.boolValue(obj["trust_device"]) ?? true
        let effectiveGate: String? = {
            if let rawGate, !rawGate.isEmpty { return rawGate }
            if auth.hasValidGate(req) { return auth.currentSecrets.entryToken }
            return nil
        }()
        let clientKey = Self.clientKey(for: req)
        switch auth.verifyLogin(gateToken: effectiveGate, totpCode: code, trustDevice: trustDevice, clientKey: clientKey) {
        case .success(let headers):
            var syntheticCookies: [String: String] = [:]
            if let sess = Self.extractSetCookieValue(named: "tfa_wb_session", from: headers) {
                syntheticCookies["tfa_wb_session"] = sess
            }
            if let gate = Self.extractSetCookieValue(named: "tfa_wb_gate", from: headers) {
                syntheticCookies["tfa_wb_gate"] = gate
            }
            let syntheticReq = WebHTTPRequest(
                method: "GET",
                path: "/api/auth/status",
                query: [:],
                headers: [:],
                cookies: syntheticCookies,
                body: Data(),
                remoteAddress: req.remoteAddress
            )
            let csrf = auth.csrfToken(for: syntheticReq) ?? ""
            return WebHTTPResponse.json(["ok": true, "csrf_token": csrf], status: 200, extraHeaders: headers)

        case .failure(let err):
            switch err {
            case .missingGate:
                return WebHTTPResponse.json([
                    "ok": false,
                    "error": "missing_gate",
                    "message": "请先通过 TFA 提供的完整签名链接访问，或补充填写访问密钥",
                ], status: 401)
            case .invalidGate:
                return WebHTTPResponse.json([
                    "ok": false,
                    "error": "invalid_gate",
                    "message": "访问密钥不正确，请核对 TFA 弹窗中的最新链接",
                ], status: 401)
            case .invalidCode:
                return WebHTTPResponse.json([
                    "ok": false,
                    "error": "invalid_code",
                    "message": "动态验证码不正确或已过期，请重新输入 6 位数字",
                ], status: 401)
            case .rateLimited(let retryAfter):
                return WebHTTPResponse.json([
                    "ok": false,
                    "error": "rate_limited",
                    "message": "验证尝试过于频繁，请 \(retryAfter) 秒后再试",
                    "retry_after": retryAfter,
                ], status: 429, extraHeaders: [("Retry-After", String(retryAfter))])
            }
        }
    }

    // MARK: - 全量快照

    private func handleSnapshot(_ req: WebHTTPRequest) -> WebHTTPResponse {
        guard let appModel else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let sa = appModel.superagent
        var workspaces: [String] = []
        for p in WorkspaceStore.shared.projects {
            if !p.path.isEmpty, !workspaces.contains(p.path) { workspaces.append(p.path) }
        }
        let sig = computeSnapshotSignature(sa: sa, workspaces: workspaces)
        if let clientSig = req.query["sig"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !clientSig.isEmpty,
           clientSig == sig {
            return WebHTTPResponse.json([
                "unchanged": true,
                "signature": clientSig,
            ])
        }

        let machine = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let hasOnline = sa.org.registered || sa.tasks.contains { !($0.task.origin ?? "").isEmpty }

        let directReplyVal: Any = sa.lastDirectReply.map(Self.serializeDirectReply) ?? NSNull()
        let routerObj: [String: Any] = [
            "session": sa.routerSession ?? NSNull(),
            "is_live": sa.routerSession != nil,
            "is_busy": sa.routerBusy || sa.sendingToRouter,
            "sending": sa.sendingToRouter,
            "activity_line": sa.routerActivityLine,
            "default_dir": appModel.routerDirectory,
            "direct_reply": directReplyVal,
        ]
        let rolesArr: [[String: Any]] = sa.roles.map { r in
            [
                "name": r.name,
                "summary": r.scope,
                "edits": r.edits,
                "standing": r.standing,
            ]
        }
        let workflowsArr: [[String: Any]] = sa.workflows.map { w in
            [
                "id": w.id,
                "name": w.name,
                "stages": w.stages.map { ["name": $0.name, "kind": $0.kind.rawValue] },
            ]
        }
        let tasksArr = sa.tasks.map { serializeTask($0, sa: sa) }
        let knowledgeArr = sa.knowledge.map { serializeKnowledge($0.entry) }

        return WebHTTPResponse.json([
            "signature": sig,
            "machine_name": machine,
            "has_online_context": hasOnline,
            "interruptions_today": sa.interruptionsToday,
            "unindexed_done_count": sa.unindexedDoneCount,
            "knowledge_refining": sa.knowledgeRefining,
            "router": routerObj,
            "direct_reply": directReplyVal,
            "roles": rolesArr,
            "workflows": workflowsArr,
            "workspaces": workspaces,
            "tasks": tasksArr,
            "knowledge": knowledgeArr,
        ])
    }

    // MARK: - 任务详情 / 探索图谱 / 代码改动

    private func handleTaskDetail(_ id: Int64) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        guard let tv = sa.task(id) else {
            return WebHTTPResponse.error("not_found", "找不到任务 A-\(id)", status: 404)
        }
        let events = sa.taskEvents(id).map { ev -> [String: Any] in
            [
                "id": ev.id,
                "at": ev.at,
                "kind": ev.kind,
                "text": ev.text,
                "ticket_id": ev.ticketID ?? NSNull(),
            ]
        }
        let taskKB: Any = tv.knowledge.map { serializeKnowledge($0) } ?? NSNull()
        let relatedKB: [[String: Any]] = tv.relatedKnowledge.map { rk in
            if let full = try? sa.engine?.store.knowledgeEntry(id: rk.knowledgeID) {
                return serializeKnowledge(full)
            }
            return [
                "id": rk.knowledgeID,
                "label": "K-\(rk.knowledgeID)",
                "task_id": rk.taskID ?? NSNull(),
                "task_label": rk.taskID.map { "A-\($0)" } ?? NSNull(),
                "scope": "",
                "scope_short": "",
                "title": rk.title,
                "tldr": rk.tldr,
                "deliverables": "",
                "pitfalls": rk.pitfalls.joined(separator: "\n"),
                "key_files": rk.files.joined(separator: "\n"),
                "tags": [],
                "pinned": rk.pinned,
                "archived": false,
                "updated_at": 0,
            ]
        }
        return WebHTTPResponse.json([
            "task": serializeTask(tv, sa: sa),
            "events": events,
            "task_knowledge": taskKB,
            "related_knowledge": relatedKB,
        ])
    }

    private func handleTaskExplorationGraph(_ id: Int64) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        guard let tv = sa.task(id), let graph = sa.taskExplorationGraph(id) else {
            return WebHTTPResponse.error("not_found", "找不到任务 A-\(id) 的探索图谱", status: 404)
        }
        let editable = tv.task.status == .open || tv.task.status == .done
        let kbPinnedByID = Dictionary(uniqueKeysWithValues: sa.knowledge.map { ($0.id, $0.entry.pinned) })

        let nodesArr: [[String: Any]] = graph.nodes.map { n in
            let isOrigin = n.kind == .origin
            let meta: [String: Any] = [
                "scope_name": isOrigin ? Self.scopeShort(tv.task.scope) : NSNull(),
                "owner": isOrigin ? tv.task.owner : NSNull(),
                "priority": isOrigin ? tv.task.priority.label : NSNull(),
                "due": isOrigin ? (tv.task.due.map(Self.formatDateDay) ?? NSNull()) : NSNull(),
                "item_ord": n.itemOrd ?? NSNull(),
                "item_done": n.itemDone ?? NSNull(),
                "item_toggle_url": n.itemOrd.map { "/api/tasks/\(id)/items/\($0)/toggle" } ?? NSNull(),
                "item_summary_url": n.itemOrd.map { "/api/tasks/\(id)/items/\($0)/edit" } ?? NSNull(),
                "assignee_label": n.assigneeLabel ?? NSNull(),
                "ticket_id": n.ticketID ?? NSNull(),
                "role_name": n.roleName ?? NSNull(),
                "session_name": n.sessionName ?? NSNull(),
                "branch": n.branchName ?? NSNull(),
                "report_path": n.reportPath ?? NSNull(),
                "related_task_id": n.relatedTaskID ?? NSNull(),
                "href": NSNull(),
                "knowledge_id": n.knowledgeID ?? NSNull(),
                "can_unlink_kb_id": n.canUnlinkKnowledgeID ?? NSNull(),
                "pinned": n.knowledgeID.flatMap { kbPinnedByID[$0] } ?? NSNull(),
                "deliverables": n.deliverables.isEmpty ? NSNull() : n.deliverables,
                "pitfalls": n.pitfalls.isEmpty ? NSNull() : n.pitfalls,
                "key_files": n.keyFiles.isEmpty ? NSNull() : n.keyFiles,
                "digest_status": n.kind == .digest ? "active" : NSNull(),
                "covered_count": n.coveredNodeIDs.count,
                "covered_node_ids": n.coveredNodeIDs,
            ]
            return [
                "id": n.id,
                "kind": n.kind.rawValue,
                "badge": n.badge,
                "sub_badge": n.subBadge,
                "title": n.title,
                "summary": n.summary,
                "detail": n.detail,
                "status_text": n.statusText,
                "tone": n.tone.rawValue,
                "is_running": n.isRunning,
                "is_readonly": n.isReadonly,
                "timestamp": n.timestamp.map(Self.formatShortTimestamp) ?? "",
                "meta": meta,
            ]
        }

        let edgesArr: [[String: Any]] = graph.edges.map { e in
            [
                "id": e.id,
                "source": e.sourceID,
                "target": e.targetID,
                "relation": e.relation.rawValue,
                "label": e.label,
                "is_running": e.isRunning,
                "is_rework": e.isRework,
                "is_cross_task": e.isCrossTask,
            ]
        }

        return WebHTTPResponse.json([
            "task_id": tv.id,
            "task_label": tv.task.label,
            "task_title": tv.task.title,
            "signature": graph.signature,
            "should_default_expand": graph.shouldDefaultExpand,
            "compact_hint": graph.compactHint,
            "stats_text": graph.statsText,
            "cold_digest_count": graph.coldDigestCount,
            "permissions": [
                "can_manage": editable,
                "can_edit_summary": editable,
                "can_claim": tv.task.syncState == "claimable",
                "can_comment": true,
            ],
            "urls": [
                "graph_json": "/api/tasks/\(id)/exploration-graph",
                "claim": "/api/tasks/\(id)/claim",
                "approve": "/api/tasks/\(id)/approve",
                "reject": "/api/tasks/\(id)/reject",
                "answer": "/api/tasks/\(id)/reject",
                "comment": "/api/tasks/\(id)/items",
                "knowledge_links": "/api/tasks/\(id)/knowledge-links",
                "new_derived_task": "/api/tasks",
            ],
            "nodes": nodesArr,
            "edges": edgesArr,
        ])
    }

    private nonisolated func handleTaskDiff(taskID: Int64, ticketID: Int64?) async -> WebHTTPResponse {
        let lookup: (repo: String, branch: String, dir: String, error: String?) = await MainActor.run {
            guard let sa = self.appModel?.superagent else {
                return ("", "", "", "TFA 主应用未就绪")
            }
            guard let tv = sa.task(taskID) else {
                return ("", "", "", "找不到任务 A-\(taskID)")
            }
            let targetTicket: TicketView? = {
                if let tid = ticketID { return tv.ticket(tid) }
                return TaskDiff.tickets(tv).last
            }()
            guard let tk = targetTicket?.ticket else {
                return ("", "", "", "该任务暂无可查看代码改动的工单分支")
            }
            guard !tk.branch.isEmpty else {
                return ("", "", "", "工单 #\(tk.id) 没有独立代码分支")
            }
            let repo = tk.repo.isEmpty ? (tk.dir.isEmpty ? tv.task.scope : tk.dir) : tk.repo
            return (repo, tk.branch, tk.dir, nil)
        }

        if let err = lookup.error {
            return WebHTTPResponse.json([
                "base": "",
                "branch": "",
                "merged": false,
                "uncommitted": 0,
                "added": 0,
                "removed": 0,
                "truncated": false,
                "error": err,
                "files": [],
            ])
        }

        let result = await Task.detached(priority: .userInitiated) {
            TaskDiff.load(repo: lookup.repo, branch: lookup.branch, dir: lookup.dir)
        }.value

        let filesArr: [[String: Any]] = result.files.map { f in
            [
                "path": f.path,
                "old_path": f.oldPath ?? NSNull(),
                "change": f.change.rawValue,
                "added": f.added,
                "removed": f.removed,
                "truncated": f.truncated,
                "lines": f.lines.map { l -> [String: Any] in
                    let kindStr: String = {
                        switch l.kind {
                        case .context: return "context"
                        case .added: return "added"
                        case .removed: return "removed"
                        case .hunk: return "hunk"
                        case .meta: return "meta"
                        }
                    }()
                    return [
                        "kind": kindStr,
                        "text": l.text,
                        "old_no": l.oldNo ?? NSNull(),
                        "new_no": l.newNo ?? NSNull(),
                    ]
                },
            ]
        }

        return WebHTTPResponse.json([
            "base": result.base,
            "branch": result.branch,
            "merged": result.merged,
            "uncommitted": result.uncommitted,
            "added": result.added,
            "removed": result.removed,
            "truncated": result.truncated,
            "error": result.error ?? NSNull(),
            "files": filesArr,
        ])
    }

    // MARK: - 任务写操作

    private func handleTaskSuggest(_ req: WebHTTPRequest) -> WebHTTPResponse {
        guard let appModel else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let sa = appModel.superagent
        let obj = Self.parseJSONObject(req.body)
        let title = Self.stringValue(obj["title"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let request = Self.stringValue(obj["request"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let items = Self.stringArrayValue(obj["items"])
        let combined = ([title, request] + items).filter { !$0.isEmpty }.joined(separator: "\n")
        let scope = AppModel.inferProjectDirectory(text: combined, fallbackDir: appModel.routerDirectory)
        let roleNames = Set(sa.roles.map(\.name))

        let suggestions: [[String: Any]] = items.enumerated().map { idx, text in
            var assignee = AssignHeuristic.suggest(text)
            if let r = assignee.role, !roleNames.contains(r) {
                assignee = .you
            }
            return [
                "ord": idx + 1,
                "text": text,
                "assignee": assignee.raw,
                "assignee_label": assignee.label,
            ]
        }
        return WebHTTPResponse.json([
            "scope": scope,
            "suggestions": suggestions,
        ])
    }

    private func handleCreateTask(_ req: WebHTTPRequest) -> WebHTTPResponse {
        guard let appModel else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let sa = appModel.superagent
        let obj = Self.parseJSONObject(req.body)
        let title = Self.stringValue(obj["title"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else {
            return WebHTTPResponse.error("bad_request", "请填写任务标题", status: 400)
        }
        let request = Self.stringValue(obj["request"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawScope = Self.stringValue(obj["scope"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let items = Self.stringArrayValue(obj["items"]).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let combined = ([title, request] + items).filter { !$0.isEmpty }.joined(separator: "\n")
        let scope = rawScope.isEmpty
            ? AppModel.inferProjectDirectory(text: combined, fallbackDir: appModel.routerDirectory)
            : rawScope
        let priority = Self.stringValue(obj["priority"]).flatMap(TaskPriority.init(rawValue:)) ?? .medium
        let due = Self.doubleValue(obj["due"])
        let deps = Self.int64ArrayValue(obj["deps"])
        let workflow = Self.stringValue(obj["workflow"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        let relatedKBIDs = Self.int64ArrayValue(obj["related_knowledge_ids"])
        let autoAssign = Self.boolValue(obj["auto_assign"]) ?? true

        let draft = SuperagentEngine.TaskDraft(
            title: title,
            request: request.isEmpty ? title : request,
            source: .manual,
            scope: scope,
            items: items,
            workflow: (workflow?.isEmpty == false) ? workflow : nil,
            priority: priority,
            due: due,
            deps: deps,
            related: relatedKBIDs.map { .knowledge($0) }
        )

        sa.actionError = nil
        guard let newID = sa.createTask(draft) else {
            return WebHTTPResponse.error("create_failed", sa.actionError ?? "创建任务失败", status: 400)
        }

        if autoAssign, let created = sa.task(newID) {
            let roleByName = Dictionary(uniqueKeysWithValues: sa.roles.map { ($0.name, $0) })
            let allocations: [SuperagentEngine.Allocation] = created.items.compactMap { item in
                let suggested = AssignHeuristic.suggest(item.text)
                if let rName = suggested.role {
                    guard let roleDef = roleByName[rName] else {
                        return SuperagentEngine.Allocation(ord: item.ord, to: .you)
                    }
                    if roleDef.edits && scope.isEmpty {
                        return nil // 无项目目录时留给用户选目录后再分配给可写角色
                    }
                    return SuperagentEngine.Allocation(ord: item.ord, to: suggested)
                }
                return SuperagentEngine.Allocation(ord: item.ord, to: suggested)
            }
            if !allocations.isEmpty {
                sa.assign(newID, allocations, oneTicket: true)
            }
        }

        return WebHTTPResponse.json(["ok": true, "task_id": newID])
    }

    private func handleUpdateTask(_ id: Int64, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        let title = Self.stringValue(obj["title"])
        let scope = Self.stringValue(obj["scope"])
        let priority = Self.stringValue(obj["priority"]).flatMap(TaskPriority.init(rawValue:))
        let dueParam: Double?? = {
            guard obj.keys.contains("due") else { return nil }
            if obj["due"] is NSNull { return .some(nil) }
            if let d = Self.doubleValue(obj["due"]) { return .some(d) }
            return .some(nil)
        }()
        let deps: [Int64]? = obj.keys.contains("deps") ? Self.int64ArrayValue(obj["deps"]) : nil
        sa.actionError = nil
        sa.updateTask(id, title: title, scope: scope, priority: priority, due: dueParam, deps: deps)
        if let err = sa.actionError {
            return WebHTTPResponse.error("update_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleAssignTask(_ id: Int64, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        sa.actionError = nil
        if let scope = Self.stringValue(obj["scope"])?.trimmingCharacters(in: .whitespacesAndNewlines), !scope.isEmpty {
            sa.updateTask(id, scope: scope)
            if let err = sa.actionError {
                return WebHTTPResponse.error("update_scope_failed", err, status: 400)
            }
        }
        let rawAllocs = obj["allocations"] as? [[String: Any]] ?? []
        let allocations: [SuperagentEngine.Allocation] = rawAllocs.compactMap { entry in
            guard let ord = Self.intValue(entry["ord"]) else { return nil }
            let parsedAssignee: Assignee
            if entry["assignee"] is NSNull {
                parsedAssignee = .unassigned
            } else if let rawAssignee = Self.stringValue(entry["assignee"]) {
                let trimmed = rawAssignee.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed.lowercased() == "unassigned" || trimmed == "未定" {
                    parsedAssignee = .unassigned
                } else {
                    parsedAssignee = Assignee(raw: trimmed)
                }
            } else {
                return nil
            }
            return SuperagentEngine.Allocation(ord: ord, to: parsedAssignee)
        }
        guard !allocations.isEmpty else {
            return WebHTTPResponse.error("bad_request", "请至少指定一项分配方案", status: 400)
        }
        let oneTicket = Self.boolValue(obj["one_ticket"]) ?? true
        sa.assign(id, allocations, oneTicket: oneTicket)
        if let err = sa.actionError {
            return WebHTTPResponse.error("assign_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleAddItems(_ id: Int64, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        var texts = Self.stringArrayValue(obj["texts"])
        if texts.isEmpty, let single = Self.stringValue(obj["text"]) {
            texts = [single]
        }
        let cleaned = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else {
            return WebHTTPResponse.error("bad_request", "清单项内容不能为空", status: 400)
        }
        sa.actionError = nil
        sa.addItems(id, cleaned)
        if let err = sa.actionError {
            return WebHTTPResponse.error("add_item_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleToggleItem(taskID: Int64, ord: Int, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        guard let tv = sa.task(taskID), let item = tv.item(ord: ord) else {
            return WebHTTPResponse.error("not_found", "找不到任务 A-\(taskID) 的第 \(ord) 项", status: 404)
        }
        let obj = Self.parseJSONObject(req.body)
        let targetDone = Self.boolValue(obj["done"]) ?? (item.status != .done)
        sa.actionError = nil
        sa.setItemDone(taskID, ord: ord, done: targetDone)
        if let err = sa.actionError {
            return WebHTTPResponse.error("toggle_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true, "done": targetDone])
    }

    private func handleEditItem(taskID: Int64, ord: Int, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        sa.actionError = nil
        sa.actionErrors[taskID] = nil
        var touched = false
        if let text = Self.stringValue(obj["text"]) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return WebHTTPResponse.error("bad_request", "清单项文字不能为空", status: 400)
            }
            sa.editItem(taskID, ord: ord, text: trimmed)
            touched = true
            if let err = sa.actionError {
                return WebHTTPResponse.error("edit_failed", err, status: 400)
            }
        }
        if obj.keys.contains("summary"), let summary = Self.stringValue(obj["summary"]) {
            sa.editItemSummary(taskID, ord: ord, summary: summary)
            touched = true
            if let err = sa.actionErrors[taskID] ?? sa.actionError {
                return WebHTTPResponse.error("edit_summary_failed", err, status: 400)
            }
        }
        guard touched else {
            return WebHTTPResponse.error("bad_request", "请提供要修改的文字或摘要", status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleDeleteItem(taskID: Int64, ord: Int) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        sa.actionError = nil
        sa.removeItem(taskID, ord: ord)
        if let err = sa.actionError {
            return WebHTTPResponse.error("delete_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleApproveTask(_ id: Int64) async -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        sa.mergeError = nil
        sa.actionErrors[id] = nil
        await sa.approveTask(id).value
        if let err = sa.mergeError ?? sa.actionErrors[id] {
            return WebHTTPResponse.error("approve_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleRejectTask(_ id: Int64, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        let text = Self.stringValue(obj["text"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else {
            return WebHTTPResponse.error("bad_request", "请填写打回或修改意见", status: 400)
        }
        let itemOrds: [Int]? = (obj["item_ords"] as? [Any])?.compactMap { v -> Int? in
            if let n = v as? Int { return n }
            if let n = v as? NSNumber { return n.intValue }
            if let s = v as? String, let n = Int(s) { return n }
            return nil
        }
        sa.actionError = nil
        sa.rejectTask(id, text, itemOrds: itemOrds)
        if let err = sa.actionError {
            return WebHTTPResponse.error("reject_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleCancelTask(_ id: Int64) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        sa.actionErrors[id] = nil
        sa.cancelTask(id)
        if let err = sa.actionErrors[id] {
            return WebHTTPResponse.error("cancel_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleDropTask(_ id: Int64) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        sa.actionErrors[id] = nil
        sa.dropTask(id)
        if let err = sa.actionErrors[id] {
            return WebHTTPResponse.error("drop_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleRetryTask(_ id: Int64, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        sa.actionErrors[id] = nil
        if let tid = Self.int64Value(obj["ticket_id"]) {
            sa.retry(tid)
        } else {
            sa.retryTask(id)
        }
        if let err = sa.actionErrors[id] {
            return WebHTTPResponse.error("retry_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleClaimTask(_ id: Int64) async -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        await sa.org.claim(id)
        if let err = sa.org.lastError {
            return WebHTTPResponse.error("claim_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleTaskKnowledgeLinks(_ id: Int64, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        sa.actionErrors[id] = nil
        if let unlinkID = Self.int64Value(obj["unlink_id"]) {
            sa.removeTaskKnowledgeLink(id, knowledgeID: unlinkID)
        } else if let addID = Self.int64Value(obj["add_id"]) {
            sa.addTaskKnowledgeLink(id, ref: .knowledge(addID))
        } else if obj.keys.contains("knowledge_ids") {
            let ids = Self.int64ArrayValue(obj["knowledge_ids"])
            sa.setTaskKnowledgeLinks(id, knowledgeIDs: ids)
        } else {
            return WebHTTPResponse.error("bad_request", "请提供 knowledge_ids、add_id 或 unlink_id", status: 400)
        }
        if let err = sa.actionErrors[id] {
            return WebHTTPResponse.error("link_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleTicketAction(_ tid: Int64, req: WebHTTPRequest) async -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        let action = Self.stringValue(obj["action"])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let text = Self.stringValue(obj["text"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parentTaskID = sa.task(ofTicket: tid)?.id

        switch action {
        case "approve":
            sa.mergeError = nil
            if let pid = parentTaskID { sa.actionErrors[pid] = nil }
            await sa.approve(tid).value
            if let err = sa.mergeError ?? parentTaskID.flatMap({ sa.actionErrors[$0] }) {
                return WebHTTPResponse.error("approve_failed", err, status: 400)
            }
            return WebHTTPResponse.json(["ok": true])
        case "feedback":
            guard !text.isEmpty else {
                return WebHTTPResponse.error("bad_request", "请填写要发送给工单的内容", status: 400)
            }
            sa.actionError = nil
            sa.feedback(tid, text)
            if let err = sa.actionError {
                return WebHTTPResponse.error("feedback_failed", err, status: 400)
            }
            return WebHTTPResponse.json(["ok": true])
        case "retry":
            if let pid = parentTaskID { sa.actionErrors[pid] = nil }
            sa.retry(tid)
            if let err = parentTaskID.flatMap({ sa.actionErrors[$0] }) {
                return WebHTTPResponse.error("retry_failed", err, status: 400)
            }
            return WebHTTPResponse.json(["ok": true])
        case "stop":
            if let pid = parentTaskID { sa.actionErrors[pid] = nil }
            sa.stop(tid)
            if let err = parentTaskID.flatMap({ sa.actionErrors[$0] }) {
                return WebHTTPResponse.error("stop_failed", err, status: 400)
            }
            return WebHTTPResponse.json(["ok": true])
        default:
            return WebHTTPResponse.error("bad_request", "不支持的工单动作：\(action)", status: 400)
        }
    }

    // MARK: - 主管与工单双模终端 API

    private nonisolated func handleListTerminals() async -> WebHTTPResponse {
        let context: (tmux: SuperagentTmux, routerSession: String?, routerBusy: Bool, activityLine: String, views: [TicketView])? = await MainActor.run {
            guard let sa = self.appModel?.superagent else { return nil }
            return (sa.tmux, sa.routerSession, sa.routerBusy, sa.routerActivityLine, sa.views)
        }
        guard let ctx = context else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let panes = await Task.detached(priority: .utility) { ctx.tmux.snapshot() ?? [] }.value
        let liveRouter = panes.first(where: \.isRouter)
        let liveSessionNames = Set(panes.map(\.session))
        let liveTicketIDs = Set(panes.compactMap(\.ticket))

        var sessions: [[String: Any]] = [
            [
                "id": "router",
                "name": liveRouter?.session ?? ctx.routerSession ?? "主管",
                "kind": "router",
                "label": "主管",
                "subtitle": ctx.activityLine,
                "is_live": liveRouter != nil || (ctx.routerSession.map { liveSessionNames.contains($0) } ?? false),
                "is_busy": ctx.routerBusy,
                "ticket_id": NSNull(),
            ]
        ]

        let sortedTickets = ctx.views.sorted { lhs, rhs in
            if lhs.ticket.isOpen != rhs.ticket.isOpen { return lhs.ticket.isOpen }
            return lhs.id > rhs.id
        }
        for tv in sortedTickets.prefix(24) {
            let role = tv.ticket.role.isEmpty ? "执行者" : tv.ticket.role
            let sessionName = tv.ticket.session
            let isLive = liveTicketIDs.contains(tv.id) || (!sessionName.isEmpty && liveSessionNames.contains(sessionName))
            guard tv.ticket.isOpen || isLive || !sessionName.isEmpty || !tv.ticket.reportSummary.isEmpty else { continue }
            sessions.append([
                "id": "ticket:\(tv.id)",
                "name": sessionName.isEmpty ? "工单 #\(tv.id)" : sessionName,
                "kind": "ticket",
                "label": "工单 #\(tv.id) · \(role)",
                "subtitle": tv.ticket.title,
                "is_live": isLive,
                "is_busy": tv.stage == .working(queued: false),
                "ticket_id": tv.id,
                "stage_label": tv.stage.label,
                "tone": Self.ticketTone(for: tv).rawValue,
            ])
        }

        return WebHTTPResponse.json(["sessions": sessions])
    }

    private nonisolated func handleTerminalScreen(target: String) async -> WebHTTPResponse {
        enum ScreenTarget: Sendable {
            case router(tmux: SuperagentTmux, session: String?, isBusy: Bool, activityLine: String)
            case ticket(tmux: SuperagentTmux, ticketID: Int64, session: String, isBusy: Bool, title: String, stageLabel: String, archiveText: String)
            case missing(String)
        }

        let resolved: ScreenTarget = await MainActor.run {
            guard let sa = self.appModel?.superagent else { return .missing("TFA 主应用未就绪") }
            if target == "router" {
                return .router(tmux: sa.tmux, session: sa.routerSession, isBusy: sa.routerBusy, activityLine: sa.routerActivityLine)
            }
            if target.hasPrefix("ticket:"), let tid = Int64(target.dropFirst("ticket:".count)) {
                let tv = sa.views.first(where: { $0.id == tid }) ?? (try? sa.engine?.view(tid))
                guard let tv else { return .missing("找不到工单 #\(tid)") }
                let archive = ((try? sa.engine?.store.ticketArchive(tid)) ?? nil) ?? ""
                let fallback = archive.isEmpty
                    ? [tv.ticket.ack, tv.ticket.reportSummary].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n")
                    : archive
                return .ticket(
                    tmux: sa.tmux,
                    ticketID: tid,
                    session: tv.ticket.session,
                    isBusy: tv.stage == .working(queued: false),
                    title: tv.ticket.title,
                    stageLabel: tv.stage.label,
                    archiveText: fallback
                )
            }
            return .missing("无效的终端目标：\(target)")
        }

        let now = Date().timeIntervalSince1970
        switch resolved {
        case .missing(let msg):
            return WebHTTPResponse.error("not_found", msg, status: 404)

        case .router(let tmux, let session, let isBusy, let activityLine):
            let captured = await Task.detached(priority: .userInitiated) { () -> (ansi: String, sessionName: String, isLive: Bool) in
                let panes = tmux.snapshot() ?? []
                let pane = panes.first(where: \.isRouter) ?? session.flatMap { s in panes.first(where: { $0.session == s }) }
                guard let pane else { return ("", session ?? "主管", false) }
                let out = tmux.run(["capture-pane", "-e", "-p", "-J", "-S", "-220", "-t", pane.pane]).out
                return (out, pane.session, true)
            }.value
            let plain = Self.stripANSI(captured.ansi)
            return WebHTTPResponse.json([
                "ok": true,
                "ansi": captured.ansi,
                "plain": plain,
                "is_live": captured.isLive,
                "is_busy": isBusy,
                "session_name": captured.sessionName,
                "activity_line": activityLine,
                "updated_at": now,
            ])

        case .ticket(let tmux, let tid, let session, let isBusy, let title, let stageLabel, let archiveText):
            let captured = await Task.detached(priority: .userInitiated) { () -> (ansi: String, sessionName: String, isLive: Bool) in
                let panes = tmux.snapshot() ?? []
                let pane = panes.first(where: { $0.ticket == tid }) ?? (!session.isEmpty ? panes.first(where: { $0.session == session }) : nil)
                guard let pane else { return ("", session.isEmpty ? "工单 #\(tid)" : session, false) }
                let out = tmux.run(["capture-pane", "-e", "-p", "-J", "-S", "-220", "-t", pane.pane]).out
                return (out, pane.session, true)
            }.value
            let ansi = captured.isLive ? captured.ansi : archiveText
            let plain = Self.stripANSI(ansi)
            return WebHTTPResponse.json([
                "ok": true,
                "ansi": ansi,
                "plain": plain,
                "is_live": captured.isLive,
                "is_busy": isBusy,
                "session_name": captured.sessionName,
                "activity_line": captured.isLive ? "\(stageLabel) · \(title)" : "终端已结束（显示归档输出）",
                "updated_at": now,
            ])
        }
    }

    private nonisolated static let maxInputUploadBytes = 15 * 1024 * 1024

    private nonisolated func handleInputUpload(_ req: WebHTTPRequest) -> WebHTTPResponse {
        // Base64 体积约为原始数据的 4/3，超过 22MB 的请求体可直接拒绝以防内存滥用
        guard req.body.count <= 22 * 1024 * 1024 else {
            return WebHTTPResponse.error("payload_too_large", "上传内容不能超过 15 MB", status: 413)
        }
        let obj = Self.parseJSONObject(req.body)
        let rawBase64 = Self.stringValue(obj["data_base64"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawBase64.isEmpty else {
            return WebHTTPResponse.error("bad_request", "请提供附件内容（data_base64）", status: 400)
        }
        let cleanBase64: String = {
            if rawBase64.hasPrefix("data:"), let comma = rawBase64.firstIndex(of: ",") {
                return String(rawBase64[rawBase64.index(after: comma)...])
            }
            return rawBase64
        }()
        guard let data = Data(base64Encoded: cleanBase64, options: [.ignoreUnknownCharacters]) else {
            return WebHTTPResponse.error("bad_request", "附件 Base64 编码无效", status: 400)
        }
        guard data.count <= Self.maxInputUploadBytes else {
            return WebHTTPResponse.error("payload_too_large", "单个附件不能超过 15 MB", status: 413)
        }

        let rawName = Self.stringValue(obj["name"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawKind = Self.stringValue(obj["kind"])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let kind: InputAttachment.Kind = {
            switch rawKind {
            case "image": return .image
            case "snippet": return .snippet
            case "file": return .file
            default:
                let ext = (rawName as NSString).pathExtension.lowercased()
                if ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg"].contains(ext) {
                    return .image
                }
                return .file
            }
        }()
        let fallbackName: String = {
            switch kind {
            case .image: return "paste.png"
            case .snippet: return "snippet.txt"
            case .file, .directory: return "upload.dat"
            }
        }()
        let preferredName = rawName.isEmpty ? fallbackName : rawName

        do {
            let attachment = try InputPipeStore.stageData(data, preferredName: preferredName, kind: kind)
            return WebHTTPResponse.json([
                "ok": true,
                "attachment": Self.serializeInputAttachment(attachment),
            ])
        } catch {
            return WebHTTPResponse.error("upload_failed", "暂存附件失败：\(error)", status: 500)
        }
    }

    private func handleRouterLive() -> WebHTTPResponse {
        guard let appModel else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let sa = appModel.superagent
        return WebHTTPResponse.json([
            "ok": true,
            "is_busy": sa.routerBusy || sa.sendingToRouter,
            "sending": sa.sendingToRouter,
            "activity_line": sa.routerActivityLine,
            "direct_reply": sa.lastDirectReply.map(Self.serializeDirectReply) ?? NSNull(),
        ])
    }

    private func handleRouterCancel() -> WebHTTPResponse {
        guard let appModel else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        appModel.superagent.cancelInputPipeline()
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleRouterSend(_ req: WebHTTPRequest) async -> WebHTTPResponse {
        guard let appModel else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        // 保留原始多行换行与代码块格式，仅用空白修剪做非空校验
        let rawText = Self.stringValue(obj["text"]) ?? ""
        let scope = Self.stringValue(obj["scope"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let autoAssign = Self.boolValue(obj["auto_assign"]) ?? false
        let mode: InputRouteMode = {
            guard let raw = Self.stringValue(obj["mode"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return .smart }
            if let exact = InputRouteMode(rawValue: raw) { return exact }
            switch raw.lowercased() {
            case "smart": return .smart
            case "quickanswer", "quick_answer": return .quickAnswer
            case "splittask", "split_task": return .splitTask
            case "terminal": return .terminal
            default: return .smart
            }
        }()
        let speedProfile: InputSpeedProfile = {
            guard let raw = Self.stringValue(obj["speed_profile"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return .fastAgy }
            if let exact = InputSpeedProfile(rawValue: raw) { return exact }
            switch raw.lowercased() {
            case "fastagy", "fast_agy": return .fastAgy
            case "localaxis", "local_axis": return .localAxis
            case "globalmodel", "global_model": return .globalModel
            default: return .fastAgy
            }
        }()
        let referencedTasks = Self.int64ArrayValue(obj["referenced_tasks"])
        let rawAttachments = (obj["attachments"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        let attachments: [InputAttachment] = rawAttachments.compactMap { dict in
            guard let path = Self.stringValue(dict["path"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty else { return nil }
            let id = Self.stringValue(dict["id"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawName = Self.stringValue(dict["name"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackName = (path as NSString).lastPathComponent
            let kindRaw = Self.stringValue(dict["kind"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "file"
            let kind = InputAttachment.Kind(rawValue: kindRaw) ?? .file
            let byteCount = Self.int64Value(dict["byte_count"]) ?? 0
            return InputAttachment(
                id: id.isEmpty ? UUID().uuidString : id,
                name: rawName.isEmpty ? (fallbackName.isEmpty ? "attachment" : fallbackName) : rawName,
                path: path,
                kind: kind,
                byteCount: byteCount
            )
        }

        let envelope = InputEnvelope(
            text: rawText,
            scope: scope,
            referencedTasks: referencedTasks,
            attachments: attachments,
            autoAssign: autoAssign,
            mode: mode,
            speedProfile: speedProfile
        )
        guard envelope.hasContent else {
            return WebHTTPResponse.error("bad_request", "请输入要发给主管的内容或添加附件", status: 400)
        }

        let knownProjects: [(name: String, path: String)] = WorkspaceStore.shared.projects
            .filter { !$0.path.isEmpty }
            .map { (name: $0.name, path: $0.path) }

        let outcome = await appModel.superagent.submitInputPipeline(
            envelope,
            routerDir: appModel.routerDirectory,
            knownProjects: knownProjects
        )

        var response: [String: Any] = [
            "ok": outcome.ok,
            "message": outcome.message,
        ]
        switch outcome.kind {
        case .orgJoined:
            response["kind"] = "org_joined"
        case .quickAnswer(let reply):
            response["kind"] = "quick_answer"
            response["direct_reply"] = Self.serializeDirectReply(reply)
        case .tasksCreated(let ids, let autoAssigned):
            response["kind"] = "tasks_created"
            response["task_ids"] = ids
            response["task_id"] = ids.first ?? NSNull()
            response["auto_assigned"] = autoAssigned
        case .attachedTicket(let tid):
            response["kind"] = "attached_ticket"
            response["ticket_id"] = tid
        case .sentToTerminal:
            response["kind"] = "sent_to_terminal"
        case .failed:
            response["kind"] = "failed"
        }
        return WebHTTPResponse.json(response, status: outcome.ok ? 200 : 400)
    }

    private func handleRouterDismissReply() -> WebHTTPResponse {
        guard let appModel else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        appModel.superagent.dismissDirectReply()
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleRouterPromoteReply(_ req: WebHTTPRequest) -> WebHTTPResponse {
        guard let appModel else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        let autoAssign = Self.boolValue(obj["auto_assign"]) ?? false
        guard let reply = appModel.superagent.lastDirectReply else {
            return WebHTTPResponse.json([
                "ok": false,
                "task_id": NSNull(),
                "message": "当前没有可转为清单任务的速答内容",
            ], status: 404)
        }
        let taskID = appModel.superagent.promoteDirectReplyToTask(reply, autoAssign: autoAssign)
        let encodedTaskID: Any = taskID ?? NSNull()
        return WebHTTPResponse.json([
            "ok": taskID != nil,
            "task_id": encodedTaskID,
        ], status: taskID != nil ? 200 : 400)
    }

    private func handleRouterRestart() async -> WebHTTPResponse {
        guard let appModel else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let dir = appModel.routerDirectory
        if let old = appModel.routerConnection {
            appModel.sessionStore.remove(tfaID: old.stableID)
            old.disconnect()
            appModel.connections.removeAll { $0.id == old.id }
        }
        guard let name = await appModel.superagent.restartRouter(dir: dir) else {
            return WebHTTPResponse.error("restart_failed", "主管重启失败，请确认 tmux 与命令行工具可用", status: 500)
        }
        appModel.adoptSuperagentSession(name, isRouter: true)
        return WebHTTPResponse.json(["ok": true, "session": name])
    }

    private nonisolated func handleTerminalInput(_ req: WebHTTPRequest) async -> WebHTTPResponse {
        let obj = Self.parseJSONObject(req.body)
        let target = (Self.stringValue(obj["target"]) ?? "router").trimmingCharacters(in: .whitespacesAndNewlines)
        let literal = Self.stringValue(obj["literal"])
        let key = Self.stringValue(obj["key"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = Self.stringValue(obj["raw"])
        guard (literal?.isEmpty == false) || (key?.isEmpty == false) || (raw?.isEmpty == false) else {
            return WebHTTPResponse.error("bad_request", "请提供 literal、key 或 raw 输入内容", status: 400)
        }

        // 在主线程解析 tmux 实例与会话信息；目标为主管且未启动时自动先唤醒！
        let prep: (tmux: SuperagentTmux, ticketID: Int64?, sessionName: String?, isRouter: Bool, error: String?) = await MainActor.run {
            guard let appModel = self.appModel else {
                return (SuperagentTmux(), nil, nil, false, "TFA 主应用未就绪")
            }
            let sa = appModel.superagent
            if target == "router" {
                return (sa.tmux, nil, sa.routerSession, true, nil)
            }
            if target.hasPrefix("ticket:"), let tid = Int64(target.dropFirst("ticket:".count)) {
                let tv = sa.views.first(where: { $0.id == tid }) ?? (try? sa.engine?.view(tid))
                guard let tv else { return (sa.tmux, nil, nil, false, "找不到工单 #\(tid)") }
                return (sa.tmux, tid, tv.ticket.session.isEmpty ? nil : tv.ticket.session, false, nil)
            }
            return (sa.tmux, nil, nil, false, "无效的终端目标：\(target)")
        }
        if let err = prep.error {
            return WebHTTPResponse.error("not_found", err, status: 404)
        }

        var paneTarget: String? = await Task.detached(priority: .userInitiated) {
            let panes = prep.tmux.snapshot() ?? []
            if prep.isRouter {
                return panes.first(where: \.isRouter)?.pane
                    ?? prep.sessionName.flatMap { s in panes.first(where: { $0.session == s })?.pane }
            }
            if let tid = prep.ticketID, let p = panes.first(where: { $0.ticket == tid })?.pane {
                return p
            }
            if let s = prep.sessionName, let p = panes.first(where: { $0.session == s })?.pane {
                return p
            }
            return nil
        }.value

        // 主管未启动时自动拉起再送键
        if paneTarget == nil, prep.isRouter {
            let opened: String? = await { @MainActor in
                guard let appModel = self.appModel else { return nil }
                guard let name = await appModel.superagent.openRouter(dir: appModel.routerDirectory, forceRetype: true) else { return nil }
                appModel.adoptSuperagentSession(name, isRouter: true)
                return name
            }()
            if let opened {
                paneTarget = await Task.detached(priority: .userInitiated) {
                    let panes = prep.tmux.snapshot() ?? []
                    return panes.first(where: \.isRouter)?.pane
                        ?? panes.first(where: { $0.session == opened })?.pane
                        ?? "=\(opened):"
                }.value
            }
        }

        guard let resolvedPane = paneTarget else {
            return WebHTTPResponse.error("terminal_offline", prep.isRouter ? "主管终端启动失败" : "该工单终端已结束，无法继续输入", status: 409)
        }

        let tokens = Self.buildTerminalTokens(literal: literal, key: key, raw: raw)
        guard !tokens.isEmpty else {
            return WebHTTPResponse.error("bad_request", "未识别到可发送的按键或文本", status: 400)
        }

        let sendError: String? = await Task.detached(priority: .userInitiated) {
            for token in tokens {
                let r: (status: Int32, out: String, err: String)
                switch token {
                case .literal(let s):
                    r = prep.tmux.run(["send-keys", "-t", resolvedPane, "-l", "--", s])
                case .key(let k):
                    r = prep.tmux.run(["send-keys", "-t", resolvedPane, k])
                }
                if r.status != 0 {
                    let msg = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
                    return msg.isEmpty ? "发送终端输入失败" : msg
                }
            }
            return nil
        }.value

        if let sendError {
            return WebHTTPResponse.error("send_failed", sendError, status: 500)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    // MARK: - 知识库 API

    private func handleSaveKnowledge(_ req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        let id = Self.int64Value(obj["id"])
        let title = Self.stringValue(obj["title"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else {
            return WebHTTPResponse.error("bad_request", "知识卡标题不能为空", status: 400)
        }
        let scope = Self.stringValue(obj["scope"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tldr = Self.stringValue(obj["tldr"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let outcomes = Self.parseMultilineList(obj["deliverables"] ?? obj["outcomes"])
        let pitfalls = Self.parseMultilineList(obj["pitfalls"])
        let files = Self.parseMultilineList(obj["key_files"] ?? obj["files"])
        let tags = Self.parseTagList(obj["tags"])

        let draft = KnowledgeDraft(
            scope: scope,
            title: title,
            tldr: tldr,
            outcomes: outcomes,
            pitfalls: pitfalls,
            files: files,
            tags: tags
        )
        sa.actionError = nil
        guard var saved = sa.saveKnowledge(id: id, draft: draft) else {
            return WebHTTPResponse.error("save_failed", sa.actionError ?? "保存知识卡失败", status: 400)
        }
        if let pinned = Self.boolValue(obj["pinned"]), saved.pinned != pinned {
            sa.setKnowledgePinned(saved.id, pinned: pinned)
            saved.pinned = pinned
        }
        return WebHTTPResponse.json(["ok": true, "knowledge": serializeKnowledge(saved)])
    }

    private func handlePinKnowledge(_ id: Int64, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        let currentPinned = sa.knowledge.first(where: { $0.id == id })?.entry.pinned
            ?? ((try? sa.engine?.store.knowledgeEntry(id: id)?.pinned) ?? false)
        let target = Self.boolValue(obj["pinned"]) ?? !currentPinned
        sa.actionError = nil
        sa.setKnowledgePinned(id, pinned: target)
        if let err = sa.actionError {
            return WebHTTPResponse.error("pin_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true, "pinned": target])
    }

    private func handleArchiveKnowledge(_ id: Int64, req: WebHTTPRequest) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        let obj = Self.parseJSONObject(req.body)
        let archived = Self.boolValue(obj["archived"]) ?? true
        sa.actionError = nil
        sa.setKnowledgeArchived(id, archived: archived)
        if let err = sa.actionError {
            return WebHTTPResponse.error("archive_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true, "archived": archived])
    }

    private func handleRefineKnowledge(_ id: Int64) -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        sa.actionError = nil
        sa.refineKnowledge(id)
        if let err = sa.actionError {
            return WebHTTPResponse.error("refine_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    private func handleBackfillKnowledge() -> WebHTTPResponse {
        guard let sa = appModel?.superagent else {
            return WebHTTPResponse.error("unavailable", "TFA 主应用未就绪", status: 503)
        }
        sa.actionError = nil
        sa.backfillCompletedTasks(aiRefine: true)
        if let err = sa.actionError {
            return WebHTTPResponse.error("backfill_failed", err, status: 400)
        }
        return WebHTTPResponse.json(["ok": true])
    }

    // MARK: - 序列化辅助

    private func serializeTask(_ tv: TaskView, sa: SuperagentRuntime) -> [String: Any] {
        let t = tv.task
        let (stText, stTone) = Self.taskStatusTag(for: tv)
        let section: String = {
            if !t.isOpen { return "done" }
            if t.syncState == "claimable" { return "claimable" }
            if !tv.needsYou.isEmpty { return "needs_you" }
            if tv.unassignedCount > 0 { return "unassigned" }
            return "doing"
        }()

        let originBadge: [String: Any] = {
            if let origin = t.origin, !origin.isEmpty {
                let orgName = sa.org.organizationName(for: origin)
                let suffix = (t.originID ?? "").isEmpty ? "" : " · T-\(t.originID!)"
                return [
                    "text": "线上 · " + (orgName.isEmpty ? "组织" : orgName) + suffix,
                    "is_online": true,
                ]
            }
            let proj = Self.scopeShort(t.scope)
            return [
                "text": proj.isEmpty ? "本地项目" : "本地 · \(proj)",
                "is_online": false,
            ]
        }()

        let needsArr: [[String: Any]] = tv.needsYou.map { need in
            let tk = tv.ticket(needing: need)
            let prompt: String = {
                switch need {
                case .answer: return tk?.ticket.attention ?? ""
                case .review: return tv.reviewSummary ?? tk?.ticket.reportSummary ?? ""
                case .blocked: return tv.syncConflicts.first?.line ?? tk?.ticket.reportSummary ?? ""
                case .failed: return tk?.ticket.reportSummary ?? ""
                case .delivery: return tk?.ticket.deliveryError ?? ""
                case .stalled: return "一直没回报，可补充说明或重试"
                }
            }()
            return [
                "kind": need.rawValue,
                "label": need.label,
                "ticket_id": tk?.id ?? NSNull(),
                "prompt": prompt,
            ]
        }

        let diffTicketIDs = TaskDiff.tickets(tv).map(\.id)
        let canOneClickFinish = t.isOpen && t.stageKind == .review && tv.syncConflicts.isEmpty && diffTicketIDs.isEmpty

        let itemsArr: [[String: Any]] = tv.items.map { i in
            [
                "id": i.id,
                "ord": i.ord,
                "text": i.text,
                "assignee": i.assignee.raw,
                "assignee_label": i.assignee.label,
                "status": i.status.rawValue,
                "status_label": i.status.label,
                "ticket_id": i.ticketID ?? NSNull(),
                "summary": i.summary,
            ]
        }

        let ticketsArr: [[String: Any]] = tv.tickets.map { tk in
            [
                "id": tk.id,
                "role": tk.ticket.role.isEmpty ? "执行者" : tk.ticket.role,
                "stage_label": tk.stage.label,
                "tone": Self.ticketTone(for: tk).rawValue,
                "is_open": tk.ticket.isOpen,
                "is_running": tk.stage == .working(queued: false),
                "session": tk.ticket.session,
                "branch": tk.ticket.branch,
                "ack": tk.ticket.ack,
                "report_summary": tk.ticket.reportSummary,
                "attention": tk.ticket.attention ?? NSNull(),
            ]
        }

        return [
            "id": t.id,
            "label": t.label,
            "title": t.title,
            "request": t.request,
            "status": t.status.rawValue,
            "stage": t.stage,
            "stage_index": t.stageIndex,
            "stages": t.stages.map { ["name": $0.name, "kind": $0.kind.rawValue] },
            "priority": t.priority.rawValue,
            "priority_label": t.priority.label,
            "scope": t.scope,
            "scope_short": Self.scopeShort(t.scope),
            "origin": t.origin ?? NSNull(),
            "origin_id": t.originID ?? NSNull(),
            "origin_badge": originBadge,
            "due": t.due ?? NSNull(),
            "deps": t.deps,
            "result_summary": t.resultSummary,
            "created_at": t.createdAt,
            "updated_at": t.updatedAt,
            "state_tag": ["text": stText, "tone": stTone.rawValue],
            "section": section,
            "needs_you": needsArr,
            "done_count": tv.doneCount,
            "total_count": tv.totalCount,
            "unassigned_count": tv.unassignedCount,
            "can_one_click_finish": canOneClickFinish,
            "diff_ticket_ids": diffTicketIDs,
            "echo": sa.actionEchoes[tv.id] ?? NSNull(),
            "error": sa.actionErrors[tv.id] ?? NSNull(),
            "items": itemsArr,
            "tickets": ticketsArr,
            "knowledge_id": tv.knowledge?.id ?? NSNull(),
            "related_knowledge_ids": tv.relatedKnowledge.map(\.knowledgeID),
        ]
    }

    private func serializeKnowledge(_ e: KnowledgeEntry) -> [String: Any] {
        [
            "id": e.id,
            "label": e.kbLabel,
            "task_id": e.taskID ?? NSNull(),
            "task_label": e.taskID.map { "A-\($0)" } ?? NSNull(),
            "scope": e.scope,
            "scope_short": Self.scopeShort(e.scope),
            "title": e.title,
            "tldr": e.tldr,
            "deliverables": e.outcomes.joined(separator: "\n"),
            "pitfalls": e.pitfalls.joined(separator: "\n"),
            "key_files": e.files.joined(separator: "\n"),
            "tags": e.tags,
            "pinned": e.pinned,
            "archived": e.archived,
            "updated_at": e.updatedAt,
        ]
    }

    private nonisolated static func serializeDirectReply(_ reply: DirectSupervisorReply) -> [String: Any] {
        [
            "id": reply.id,
            "question": reply.question,
            "answer_markdown": reply.answerMarkdown,
            "suggested_title": reply.suggestedTitle,
            "suggested_items": reply.suggestedItems,
            "scope": reply.scope,
            "created_at": reply.createdAt,
            "is_streaming": reply.isStreaming,
        ]
    }

    private nonisolated static func serializeInputAttachment(_ att: InputAttachment) -> [String: Any] {
        [
            "id": att.id,
            "name": att.name,
            "path": att.path,
            "kind": att.kind.rawValue,
            "byte_count": att.byteCount,
        ]
    }

    private func computeSnapshotSignature(sa: SuperagentRuntime, workspaces: [String]) -> String {
        let replySig: String = {
            guard let r = sa.lastDirectReply else { return "" }
            return "\(r.id):\(r.isStreaming ? 1 : 0):\(r.answerMarkdown.count)"
        }()
        var parts: [String] = [
            "R|\(sa.routerSession ?? "")|\((sa.routerBusy || sa.sendingToRouter) ? 1 : 0)|\(sa.sendingToRouter ? 1 : 0)|\(sa.routerActivityLine)|\(replySig)",
            "M|\(sa.interruptionsToday)|\(sa.unindexedDoneCount)|\(sa.knowledgeRefining ? 1 : 0)|\(sa.org.registered ? 1 : 0)",
            "W|\(workspaces.joined(separator: ","))",
        ]
        for tv in sa.tasks {
            let t = tv.task
            let needs = tv.needsYou.map(\.rawValue).joined(separator: ",")
            let itemsSig = tv.items.map { "\($0.ord):\($0.status.rawValue):\($0.assignee.raw):\($0.summary.count)" }.joined(separator: ";")
            let ticketsSig = tv.tickets.map { "\($0.id):\($0.stage.label):\($0.ticket.updatedAt)" }.joined(separator: ";")
            parts.append("T|\(t.id)|\(t.status.rawValue)|\(t.stage)|\(t.updatedAt)|\(needs)|\(sa.actionEchoes[t.id] ?? "")|\(sa.actionErrors[t.id] ?? "")|\(itemsSig)|\(ticketsSig)")
        }
        for kv in sa.knowledge {
            let e = kv.entry
            parts.append("K|\(e.id)|\(e.pinned ? 1 : 0)|\(e.archived ? 1 : 0)|\(e.updatedAt)|\(e.title)")
        }
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\n").utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 终端按键映射与 ANSI 清洗（纯函数）

    private enum TerminalSendToken: Sendable {
        case literal(String)
        case key(String)
    }

    private nonisolated static let allowedKeys: Set<String> = {
        var s: Set<String> = [
            "Enter", "Escape", "Tab", "BTab", "BSpace", "DC", "Space",
            "Up", "Down", "Left", "Right", "Home", "End", "PPage", "NPage",
        ]
        for scalar in UnicodeScalar("a").value...UnicodeScalar("z").value {
            if let u = UnicodeScalar(scalar) {
                s.insert("C-\(Character(u))")
            }
        }
        for n in 1...12 { s.insert("F\(n)") }
        return s
    }()

    private nonisolated static func buildTerminalTokens(literal: String?, key: String?, raw: String?) -> [TerminalSendToken] {
        var out: [TerminalSendToken] = []
        if let literal, !literal.isEmpty {
            out.append(.literal(literal))
        }
        if let key, !key.isEmpty, allowedKeys.contains(key) {
            out.append(.key(key))
        }
        if let raw, !raw.isEmpty {
            out.append(contentsOf: parseRawTerminalInput(raw))
        }
        return out
    }

    /// 将 xterm `onData` 原始字节流精准映射为 `tmux send-keys` 序列（支持 UTF-8 中文批量直传 + CSI 方向键 + Ctrl 组合键）。
    private nonisolated static func parseRawTerminalInput(_ raw: String) -> [TerminalSendToken] {
        var tokens: [TerminalSendToken] = []
        var buffer = ""
        func flush() {
            if !buffer.isEmpty {
                tokens.append(.literal(buffer))
                buffer = ""
            }
        }

        let chars = Array(raw)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            // ESC 序列
            if ch == "\u{1b}" {
                flush()
                if i + 2 < chars.count, chars[i + 1] == "[" {
                    let c2 = chars[i + 2]
                    switch c2 {
                    case "A": tokens.append(.key("Up")); i += 3; continue
                    case "B": tokens.append(.key("Down")); i += 3; continue
                    case "C": tokens.append(.key("Right")); i += 3; continue
                    case "D": tokens.append(.key("Left")); i += 3; continue
                    case "H": tokens.append(.key("Home")); i += 3; continue
                    case "F": tokens.append(.key("End")); i += 3; continue
                    case "Z": tokens.append(.key("BTab")); i += 3; continue
                    default: break
                    }
                    if i + 3 < chars.count, chars[i + 3] == "~" {
                        switch c2 {
                        case "3": tokens.append(.key("DC")); i += 4; continue
                        case "5": tokens.append(.key("PPage")); i += 4; continue
                        case "6": tokens.append(.key("NPage")); i += 4; continue
                        case "1", "7": tokens.append(.key("Home")); i += 4; continue
                        case "4", "8": tokens.append(.key("End")); i += 4; continue
                        default: break
                        }
                    }
                } else if i + 2 < chars.count, chars[i + 1] == "O" {
                    switch chars[i + 2] {
                    case "A": tokens.append(.key("Up")); i += 3; continue
                    case "B": tokens.append(.key("Down")); i += 3; continue
                    case "C": tokens.append(.key("Right")); i += 3; continue
                    case "D": tokens.append(.key("Left")); i += 3; continue
                    case "H": tokens.append(.key("Home")); i += 3; continue
                    case "F": tokens.append(.key("End")); i += 3; continue
                    default: break
                    }
                }
                tokens.append(.key("Escape"))
                i += 1
                continue
            }

            if ch == "\r" {
                flush()
                tokens.append(.key("Enter"))
                if i + 1 < chars.count, chars[i + 1] == "\n" { i += 2 } else { i += 1 }
                continue
            }
            if ch == "\n" {
                flush()
                tokens.append(.key("Enter"))
                i += 1
                continue
            }
            if ch == "\t" {
                flush()
                tokens.append(.key("Tab"))
                i += 1
                continue
            }
            if ch == "\u{7f}" || ch == "\u{08}" {
                flush()
                tokens.append(.key("BSpace"))
                i += 1
                continue
            }
            if let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1, scalar.value >= 1 && scalar.value <= 26 {
                flush()
                let letterVal = UnicodeScalar("a").value + (scalar.value - 1)
                if let u = UnicodeScalar(letterVal) {
                    tokens.append(.key("C-\(Character(u))"))
                }
                i += 1
                continue
            }
            buffer.append(ch)
            i += 1
        }
        flush()
        return tokens
    }

    private nonisolated static let ansiRegex = try? NSRegularExpression(pattern: #"\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*(?:\x07|\x1B\\)|[@-Z\\-_])"#)

    private nonisolated static func stripANSI(_ s: String) -> String {
        guard let re = ansiRegex, !s.isEmpty else { return s }
        let range = NSRange(location: 0, length: (s as NSString).length)
        return re.stringByReplacingMatches(in: s, range: range, withTemplate: "")
    }

    // MARK: - 通用解析与格式化工具

    private nonisolated static func taskStatusTag(for view: TaskView) -> (text: String, tone: TaskRelationStatusTone) {
        switch view.task.status {
        case .done: return ("已完成", .positive)
        case .cancelled: return ("已取消", .neutral)
        case .dropped: return ("已放弃", .neutral)
        case .open: break
        }
        if view.task.syncState == "claimable" { return ("待领取", .neutral) }
        if let need = view.needsYou.first {
            let tone: TaskRelationStatusTone = (need == .failed || need == .delivery) ? .error : .attention
            return (need.label, tone)
        }
        if view.reviewing { return ("评审中", .active) }
        if view.unassignedCount > 0 { return ("待分配", .neutral) }
        return (view.task.stage, .active)
    }

    private nonisolated static func ticketTone(for tv: TicketView) -> TaskRelationStatusTone {
        switch tv.stage {
        case .person(.failed), .person(.delivery): return .error
        case .person: return .attention
        case .working(let queued): return queued ? .neutral : .active
        case .idle: return .neutral
        case .ended(.done): return .positive
        case .ended: return tv.ticket.reportState == .failed ? .error : .neutral
        }
    }

    private nonisolated static func scopeShort(_ scope: String) -> String {
        let trimmed = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let last = (trimmed as NSString).lastPathComponent
        return last == "/" ? "" : last
    }

    private nonisolated static func formatDateDay(_ ts: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }

    private nonisolated static func formatShortTimestamp(_ ts: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }

    private nonisolated static func clientKey(for req: WebHTTPRequest) -> String {
        if let cf = req.headers["cf-connecting-ip"]?.trimmingCharacters(in: .whitespacesAndNewlines), !cf.isEmpty {
            return cf
        }
        if let xff = req.headers["x-forwarded-for"]?.split(separator: ",").first.map({ String($0).trimmingCharacters(in: .whitespacesAndNewlines) }),
           !xff.isEmpty {
            return xff
        }
        let remote = req.remoteAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return remote.isEmpty ? "unknown" : remote
    }

    private nonisolated static func extractSetCookieValue(named name: String, from headers: [(String, String)]) -> String? {
        let prefix = "\(name)="
        for (k, v) in headers where k.lowercased() == "set-cookie" {
            let pair = v.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            if pair.hasPrefix(prefix) {
                return String(pair.dropFirst(prefix.count))
            }
        }
        return nil
    }

    private nonisolated static func parseJSONObject(_ data: Data) -> [String: Any] {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    private nonisolated static func stringValue(_ raw: Any?) -> String? {
        if let s = raw as? String { return s }
        if let n = raw as? NSNumber { return n.stringValue }
        return nil
    }

    private nonisolated static func boolValue(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = raw as? String {
            switch s.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    private nonisolated static func intValue(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }

    private nonisolated static func int64Value(_ raw: Any?) -> Int64? {
        if let i = raw as? Int64 { return i }
        if let i = raw as? Int { return Int64(i) }
        if let n = raw as? NSNumber { return n.int64Value }
        if let s = raw as? String { return Int64(s) }
        return nil
    }

    private nonisolated static func doubleValue(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s) }
        return nil
    }

    private nonisolated static func stringArrayValue(_ raw: Any?) -> [String] {
        if let arr = raw as? [String] { return arr }
        if let arr = raw as? [Any] { return arr.compactMap(stringValue) }
        return []
    }

    private nonisolated static func int64ArrayValue(_ raw: Any?) -> [Int64] {
        if let arr = raw as? [Int64] { return arr }
        if let arr = raw as? [Int] { return arr.map(Int64.init) }
        if let arr = raw as? [Any] { return arr.compactMap(int64Value) }
        return []
    }

    private nonisolated static func parseMultilineList(_ raw: Any?) -> [String] {
        if let arr = raw as? [String] {
            return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if let arr = raw as? [Any] {
            return arr.compactMap(stringValue).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if let s = raw as? String {
            return s.split(whereSeparator: \.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return []
    }

    private nonisolated static func parseTagList(_ raw: Any?) -> [String] {
        if let arr = raw as? [String] {
            return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if let arr = raw as? [Any] {
            return arr.compactMap(stringValue).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if let s = raw as? String {
            return s.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace })
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return []
    }
}
