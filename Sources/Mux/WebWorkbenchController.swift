import Foundation
import Observation

/// 「我的工作」内置远程 Web 工作台控制器。
///
/// 职责：
/// - 管理本地 `WebWorkbenchServer`（仅绑定 `127.0.0.1`，默认优先固定端口 `15180`，被占用时自动回退随机端口）；
/// - 支持双公网通道：内置独立 `CloudflaredRunner` 快速隧道（可独立开关）与复用 TFA 的 SSH 反向转发隧道；
/// - 懒生成并复用 `AppModel` 的单条 Keychain 聚合字典（`SSHPasswordStore`）持久化 `WebWorkbenchSecrets`，
///   零额外钥匙串弹窗，且随机器加密备份自动保留；
/// - 提供设备踢出（递增 `sessionEpoch`）、全量密钥重置与随 TFA 自启动配置。
@MainActor
@Observable
final class WebWorkbenchController {
    /// 存入 `AppModel.hostPasswords`（单条 Keychain + 本地加密备份）的键名。
    static let secretsStorageKey = "webworkbench.secrets.v1"
    /// 默认固定本地端口，便于 SSH 反向转发指向稳定端口（被占用时启动自动回退随机端口）。
    static let defaultPreferredPort = 15180

    private static let autoStartDefaultsKey = "webWorkbench.autoStart.v1"
    private static let preferredPortDefaultsKey = "webWorkbench.preferredPort.v1"
    private static let cloudflareEnabledDefaultsKey = "webWorkbench.cloudflareEnabled.v1"

    /// 独立的 cloudflared 运行器，避免把内置工作台混入用户手动配置的公网隧道列表。
    private let cfRunner = CloudflaredRunner()
    private let tunnelID = UUID()

    @ObservationIgnored private weak var appModel: AppModel?
    @ObservationIgnored private var server: WebWorkbenchServer?
    @ObservationIgnored private var auth: WebWorkbenchAuthenticator?
    @ObservationIgnored private var api: WebWorkbenchAPI?
    /// 若用户在 Keychain 异步加载完成前手动触发了踢出或重置，防止旧快照回滚覆盖新密钥。
    @ObservationIgnored private var userMutatedSecrets = false

    /// 本地 HTTP 服务是否处于运行态。
    private(set) var isRunning = false
    /// 本地回环服务当前实际绑定的端口（未运行时为 0）。
    private(set) var localPort = 0
    /// 用户偏好的固定本地端口（1024...65535，默认 15180）。
    private(set) var preferredPort: Int = WebWorkbenchController.loadPreferredPort()
    /// 本地服务启动或运行时最近一次错误文案。
    private(set) var lastError: String?
    /// 当前生效的访问密钥（入场令牌 + TOTP 密钥 + 会话签名密钥 + 会话纪元）。
    private(set) var secrets: WebWorkbenchSecrets?

    /// 随 TFA 启动自动开启远程 Web 工作台（默认关闭，用户显式开启后生效）。
    var autoStart: Bool = UserDefaults.standard.bool(forKey: WebWorkbenchController.autoStartDefaultsKey) {
        didSet {
            UserDefaults.standard.set(autoStart, forKey: Self.autoStartDefaultsKey)
        }
    }

    /// 是否同时启用内置 Cloudflare 公网隧道（关闭时仅停用 cloudflared，保留本地服务供 SSH 反向转发使用）。
    var cloudflareEnabled: Bool = WebWorkbenchController.loadCloudflareEnabled() {
        didSet {
            UserDefaults.standard.set(cloudflareEnabled, forKey: Self.cloudflareEnabledDefaultsKey)
            syncCloudflareTunnelState()
        }
    }

    init() {}

    // MARK: - Derived state

    /// 当前应作为转发目标的本地端口（运行中取实际绑定端口，未运行时取偏好固定端口）。
    var effectiveTargetPort: Int {
        localPort > 0 ? localPort : preferredPort
    }

    /// 内置 Cloudflare Quick Tunnel 的当前状态。
    var tunnelState: TunnelState {
        cfRunner.state(tunnelID)
    }

    /// cloudflared 分配的公网基础地址（不含 `?k=` 入场令牌）。
    var publicBaseURL: String? {
        cfRunner.url(tunnelID)
    }

    /// 携带入场令牌 `?k=` 的完整 Cloudflare 公网访问地址。
    var signedPublicURL: String? {
        guard isRunning,
              cloudflareEnabled,
              let base = publicBaseURL,
              let token = secrets?.entryToken, !token.isEmpty else { return nil }
        return "\(base)/?k=\(token)"
    }

    /// 携带入场令牌 `?k=` 的本机回环访问地址（便于未装 cloudflared 时本机浏览器直连测试）。
    var localSignedURL: String? {
        guard isRunning,
              localPort > 0,
              let token = secrets?.entryToken, !token.isEmpty else { return nil }
        return "http://127.0.0.1:\(localPort)/?k=\(token)"
    }

    /// 所有指向本机工作台端口的 SSH 反向转发隧道。
    var linkedSSHTunnels: [SSHTunnel] {
        guard let tunnels = appModel?.sshTunnels else { return [] }
        let target = effectiveTargetPort
        return tunnels.filter { $0.localPort == target || $0.localPort == preferredPort }
    }

    /// 判断某条 SSH 反向隧道是否指向当前工作台端口。
    func isLinkedSSHTunnel(_ tunnel: SSHTunnel) -> Bool {
        tunnel.localPort == preferredPort || (localPort > 0 && tunnel.localPort == localPort)
    }

    /// 读取关联 SSH 隧道的实时连接状态。
    func sshTunnelState(_ tunnel: SSHTunnel) -> TunnelState {
        appModel?.tunnelRunner.state(tunnel.id) ?? .stopped
    }

    /// 拼装不带 `?k=` 的 SSH 转发基础地址（便于紧凑展示）。
    func baseSSHURL(for tunnel: SSHTunnel) -> String {
        "http://\(Self.hostBracketed(tunnel.serverIP)):\(tunnel.remotePort)"
    }

    /// 拼装携带 `?k=` 入场令牌的 SSH 反向转发完整访问地址。
    func signedSSHURL(for tunnel: SSHTunnel) -> String? {
        guard let token = secrets?.entryToken, !token.isEmpty else { return nil }
        return "\(baseSSHURL(for: tunnel))/?k=\(token)"
    }

    /// 汇总当前可用的公网 / 远程签名入口（Cloudflare 在线链接 + 已启用的关联 SSH 隧道），供二维码切换与状态展示。
    var activeSignedURLs: [(label: String, kind: String, url: String, isConnected: Bool)] {
        guard isRunning else { return [] }
        var items: [(label: String, kind: String, url: String, isConnected: Bool)] = []
        if let cfURL = signedPublicURL {
            items.append((
                label: "Cloudflare",
                kind: "cloudflare",
                url: cfURL,
                isConnected: tunnelState == .running
            ))
        }
        for tunnel in linkedSSHTunnels where tunnel.enabled {
            guard let sshURL = signedSSHURL(for: tunnel) else { continue }
            let rawName = tunnel.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let shortName = (rawName.isEmpty || rawName == "远程工作台") ? tunnel.serverIP : rawName
            items.append((
                label: "SSH · \(shortName)",
                kind: "ssh:\(tunnel.id.uuidString)",
                url: sshURL,
                isConnected: sshTunnelState(tunnel) == .running
            ))
        }
        return items
    }

    /// 是否存在任一已连通的公网 / 远程入口（Cloudflare `.running` 或任一关联 SSH 隧道 `.running`）。
    var hasActivePublicEndpoint: Bool {
        guard isRunning else { return false }
        if cloudflareEnabled, tunnelState == .running, signedPublicURL != nil {
            return true
        }
        return linkedSSHTunnels.contains { $0.enabled && sshTunnelState($0) == .running }
    }

    /// 是否存在正在连接或重连中的远程通道。
    var hasConnectingEndpoint: Bool {
        guard isRunning else { return false }
        if cloudflareEnabled, isLiveConnecting(tunnelState) {
            return true
        }
        return linkedSSHTunnels.contains { $0.enabled && isLiveConnecting(sshTunnelState($0)) }
    }

    /// 内置 cloudflared 隧道日志行。
    var logs: [String] {
        cfRunner.log(tunnelID)
    }

    /// 系统是否已安装 `cloudflared` 可执行文件。
    var cloudflaredAvailable: Bool {
        CloudflaredRunner.binaryPath() != nil
    }

    /// 面向 UI 展示的一句话状态摘要。
    var statusSummary: String {
        if let err = lastError, !err.isEmpty {
            return "启动失败"
        }
        guard isRunning else { return "已关闭" }
        let cfOnline = cloudflareEnabled && tunnelState == .running && signedPublicURL != nil
        let sshOnlineCount = linkedSSHTunnels.filter { $0.enabled && sshTunnelState($0) == .running }.count

        if cfOnline && sshOnlineCount > 0 {
            return "远程在线 · 双通道"
        }
        if cfOnline {
            return "远程在线 · Cloudflare"
        }
        if sshOnlineCount > 0 {
            return "远程在线 · SSH"
        }
        if cloudflareEnabled {
            switch tunnelState {
            case .connecting:
                return "正在打通公网…"
            case .retrying(let reason):
                return reason.isEmpty ? "隧道重连中…" : "重连中 · \(reason)"
            case .running:
                return "远程在线"
            case .stopped:
                break
            }
        }
        if linkedSSHTunnels.contains(where: { $0.enabled && sshTunnelState($0) == .connecting }) {
            return "SSH 转发连接中…"
        }
        if linkedSSHTunnels.contains(where: {
            if case .retrying = sshTunnelState($0), $0.enabled { return true }
            return false
        }) {
            return "SSH 转发重连中…"
        }
        return "仅本机可访问"
    }

    /// 用于验证器 App 扫码绑定的 `otpauth://totp/...` URI。
    func totpURI(for s: WebWorkbenchSecrets) -> String {
        let rawHost = ProcessInfo.processInfo.hostName
            .replacingOccurrences(of: ".local", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let account = rawHost.isEmpty ? "Mac" : rawHost
        return TOTPGenerator.otpauthURI(secretBase32: s.totpSecret, accountName: account, issuer: "TFA")
    }

    // MARK: - Wiring & lifecycle

    /// 由 `AppModel.start()` 挂载。
    func attach(appModel: AppModel) {
        self.appModel = appModel
        self.autoStart = UserDefaults.standard.bool(forKey: Self.autoStartDefaultsKey)
        self.preferredPort = Self.loadPreferredPort()
        self.cloudflareEnabled = Self.loadCloudflareEnabled()
    }

    /// 在 `AppModel` 异步完成 Keychain / 备份恢复后回调：同步持久化密钥，并在配置了自启动或存在已启用关联 SSH 隧道时拉起服务。
    func reloadSecretsFromHostStore(autoStartIfConfigured: Bool) {
        if !userMutatedSecrets,
           let raw = appModel?.webWorkbenchSecretsJSON(),
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(WebWorkbenchSecrets.self, from: data) {
            secrets = decoded
            auth?.updateSecrets(decoded)
        } else if let current = secrets {
            persistSecrets(current)
        }

        let hasEnabledLinkedSSH = linkedSSHTunnels.contains { $0.enabled }
        if autoStartIfConfigured && (autoStart || hasEnabledLinkedSSH) && !isRunning {
            start()
        }
    }

    /// 确保已有可用密钥；若首次使用则立即生成并持久化到 `AppModel` 的聚合密钥库。
    @discardableResult
    func ensureSecrets() -> WebWorkbenchSecrets {
        if let existing = secrets {
            return existing
        }
        if let raw = appModel?.webWorkbenchSecretsJSON(),
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(WebWorkbenchSecrets.self, from: data) {
            secrets = decoded
            return decoded
        }
        let fresh = WebWorkbenchSecrets.generate()
        secrets = fresh
        persistSecrets(fresh)
        return fresh
    }

    func setEnabled(_ on: Bool) {
        if on {
            start()
        } else {
            stop()
        }
    }

    /// 启动本地回环 HTTP 服务（优先固定端口，占用时回退随机端口），并在开启 Cloudflare 开关时拉起专属隧道。
    func start() {
        guard !isRunning else { return }
        guard let appModel else {
            lastError = "应用尚未初始化完成"
            return
        }
        lastError = nil

        let currentSecrets = ensureSecrets()
        let authenticator = WebWorkbenchAuthenticator(secrets: currentSecrets)
        let workbenchAPI = WebWorkbenchAPI(appModel: appModel, auth: authenticator)
        let httpServer = WebWorkbenchServer(handler: { req in
            await workbenchAPI.handle(req)
        })

        do {
            let boundPort: Int
            do {
                boundPort = try httpServer.start(preferredPort: preferredPort)
            } catch {
                // 偏好端口被其他进程占用时自动回退系统随机端口，不阻断远程工作台启动。
                boundPort = try httpServer.start(preferredPort: 0)
            }
            self.auth = authenticator
            self.api = workbenchAPI
            self.server = httpServer
            self.localPort = boundPort
            self.isRunning = true

            syncCloudflareTunnelState()
        } catch {
            httpServer.stop()
            self.auth = nil
            self.api = nil
            self.server = nil
            self.localPort = 0
            self.isRunning = false
            self.lastError = "本地服务启动失败：\(error.localizedDescription)"
        }
    }

    /// 停止公网隧道与本地 HTTP 服务。
    func stop() {
        cfRunner.stop(tunnelID)
        server?.stop()
        server = nil
        api = nil
        auth = nil
        localPort = 0
        isRunning = false
        lastError = nil
    }

    /// 修改工作台偏好本地端口：若正在运行则平滑重启本地服务与 Cloudflare 隧道，并按需同步更新指向旧端口的关联 SSH 隧道。
    func updatePreferredPort(_ newPort: Int, updateLinkedTunnels: Bool = true) {
        guard (1024...65535).contains(newPort) else { return }
        let oldPreferred = preferredPort
        let oldEffective = effectiveTargetPort
        preferredPort = newPort
        UserDefaults.standard.set(newPort, forKey: Self.preferredPortDefaultsKey)

        if isRunning && localPort != newPort {
            stop()
            start()
        }

        if updateLinkedTunnels, let appModel {
            let newTarget = effectiveTargetPort
            let toUpdate = appModel.sshTunnels.filter {
                ($0.localPort == oldPreferred || $0.localPort == oldEffective) && $0.localPort != newTarget
            }
            for var tunnel in toUpdate {
                tunnel.localPort = newTarget
                appModel.updateTunnel(tunnel, password: nil)
            }
        }
    }

    /// 在本地服务已运行时重新尝试建立 Cloudflare Quick Tunnel（例如刚装完 `cloudflared` 后）。
    func retryTunnel() {
        guard isRunning, localPort > 0, cloudflareEnabled else { return }
        let tunnel = CloudflaredTunnel(
            id: tunnelID,
            name: "远程 Web 工作台",
            localPort: localPort,
            enabled: true
        )
        cfRunner.restart(tunnel)
    }

    /// 递增 `sessionEpoch`，立即作废所有已签发会话 Cookie，强制所有设备重新验证 TOTP。
    func kickAllDevices() {
        var next = ensureSecrets()
        next.sessionEpoch &+= 1
        userMutatedSecrets = true
        secrets = next
        auth?.updateSecrets(next)
        persistSecrets(next)
    }

    /// 轮换全部密钥（入场令牌 `?k=`、TOTP 密钥、会话签名密钥），旧链接与所有已登录设备立即失效。
    func resetSecrets() {
        let fresh = WebWorkbenchSecrets.generate()
        userMutatedSecrets = true
        secrets = fresh
        auth?.updateSecrets(fresh)
        persistSecrets(fresh)
    }

    func clearLogs() {
        cfRunner.clearLog(tunnelID)
    }

    /// 由 `AppModel.shutdown()` 调用，防止退出后残留子进程或端口占用。
    func shutdown() {
        stop()
    }

    // MARK: - Helpers

    private func syncCloudflareTunnelState() {
        guard isRunning, localPort > 0 else {
            cfRunner.stop(tunnelID)
            return
        }
        if cloudflareEnabled {
            let tunnel = CloudflaredTunnel(
                id: tunnelID,
                name: "远程 Web 工作台",
                localPort: localPort,
                enabled: true
            )
            cfRunner.start(tunnel)
        } else {
            cfRunner.stop(tunnelID)
        }
    }

    private func isLiveConnecting(_ state: TunnelState) -> Bool {
        switch state {
        case .connecting, .retrying: return true
        case .running, .stopped: return false
        }
    }

    private static func hostBracketed(_ rawHost: String) -> String {
        let h = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.contains(":"), !h.hasPrefix("["), !h.hasSuffix("]") {
            return "[\(h)]"
        }
        return h
    }

    private static func loadPreferredPort() -> Int {
        let saved = UserDefaults.standard.integer(forKey: preferredPortDefaultsKey)
        return (1024...65535).contains(saved) ? saved : defaultPreferredPort
    }

    private static func loadCloudflareEnabled() -> Bool {
        if let val = UserDefaults.standard.object(forKey: cloudflareEnabledDefaultsKey) as? Bool {
            return val
        }
        return true
    }

    private func persistSecrets(_ value: WebWorkbenchSecrets) {
        guard let data = try? JSONEncoder().encode(value),
              let json = String(data: data, encoding: .utf8) else { return }
        appModel?.saveWebWorkbenchSecretsJSON(json)
    }
}
