import Foundation

/// Superagent 的磁盘位置。`TFA_HOME` 可整体重定向（测试 / 私有实例），默认 `~/.tfa`。
public enum SuperagentPaths {
    public static var home: URL { home(environment: ProcessInfo.processInfo.environment) }
    /// 同 `home`，但读给定的环境（`tfa` 命令行把环境显式传进来，测试可以换自己的 TFA_HOME）。
    public static func home(environment: [String: String]) -> URL {
        if let h = environment["TFA_HOME"], !h.isEmpty { return URL(fileURLWithPath: h, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tfa", isDirectory: true)
    }
    public static var database: URL { home.appendingPathComponent("superagent.db") }
    /// 主管 / 执行者的 system prompt 文件（App 启动时写入）。
    public static var promptsDir: URL { home.appendingPathComponent("superagent", isDirectory: true) }
    public static var routerPrompt: URL { promptsDir.appendingPathComponent("router.md") }
    /// 每个角色的执行者 prompt（通用规则 + 角色的运行方式与主要行为）。
    public static func rolePrompt(_ role: String) -> URL { promptsDir.appendingPathComponent("role-\(role).md") }
    /// 常驻角色的工作目录在这里：`<agentsDir>/<角色>`（不是项目，问到项目时去项目目录读）。
    public static var agentsDir: URL { home.appendingPathComponent("agents", isDirectory: true) }
    /// `tfa` 命令行的符号链接所在目录（执行终端和主管的 PATH 前缀）。
    public static var binDir: URL { home.appendingPathComponent("bin", isDirectory: true) }
    /// 每个工单的 git worktree 放在这里：`<repo名>-<工单号>`。
    public static var worktreesDir: URL { home.appendingPathComponent("worktrees", isDirectory: true) }
    /// 知识库 Markdown 镜像默认目录：`~/.tfa/knowledge/<项目名或global>/`。
    public static var knowledgeDir: URL { home.appendingPathComponent("knowledge", isDirectory: true) }
    /// 上游输入暂存目录（粘贴截图、拖入附件、CLI 管道长输入）：`~/.tfa/inbox/`。
    public static var inboxDir: URL { inboxDir(environment: ProcessInfo.processInfo.environment) }
    public static func inboxDir(environment: [String: String]) -> URL {
        home(environment: environment).appendingPathComponent("inbox", isDirectory: true)
    }
    /// 下游工单无损投递文件信箱目录：`~/.tfa/pipes/ticket-<id>/input-<seq>.md`。
    public static var pipesDir: URL { pipesDir(environment: ProcessInfo.processInfo.environment) }
    public static func pipesDir(environment: [String: String]) -> URL {
        home(environment: environment).appendingPathComponent("pipes", isDirectory: true)
    }
    public static func ticketPipeDir(_ ticketID: Int64, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        pipesDir(environment: environment).appendingPathComponent("ticket-\(ticketID)", isDirectory: true)
    }

    /// Antigravity CLI（`agy`）全局自定义 Agent 目录：默认 `~/.gemini/config/agents`。
    /// 指定了 `AGY_CONFIG_DIR` 时写进 `<AGY_CONFIG_DIR>/agents`；指定了私有 `TFA_HOME`（测试 / 隔离实例）时写进 `<TFA_HOME>/agy-agents`，不污染真实用户目录。
    public static var agyAgentsDir: URL { agyAgentsDir(environment: ProcessInfo.processInfo.environment) }
    public static func agyAgentsDir(environment: [String: String]) -> URL {
        if let custom = environment["AGY_CONFIG_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("agents", isDirectory: true)
        }
        if let tfaHome = environment["TFA_HOME"], !tfaHome.isEmpty {
            return URL(fileURLWithPath: tfaHome, isDirectory: true)
                .appendingPathComponent("agy-agents", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config/agents", isDirectory: true)
    }
    public static var agyRouterAgent: URL { agyAgentsDir.appendingPathComponent("tfa-router.md") }
    public static var agyFastRouterAgent: URL { agyAgentsDir.appendingPathComponent("tfa-fast-router.md") }
    public static func agyRoleAgent(_ agentName: String) -> URL { agyAgentsDir.appendingPathComponent("\(agentName).md") }

    /// CLI 提交后发出的 Darwin 通知名，App 收到后立刻跑一轮 Pass（否则等 2 秒心跳）。
    /// 名字带上 home 路径的稳定哈希（`hashValue` 每个进程不同，不能用），私有实例互不干扰。
    public static var changedNotification: String {
        var h: UInt32 = 2166136261
        for b in home.path.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return "com.tfa.superagent.changed." + String(h, radix: 16)
    }
}
