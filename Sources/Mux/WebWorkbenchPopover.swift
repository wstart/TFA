import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// 页头轻量状态按钮：点击弹出 `WebWorkbenchPopover`（关闭时零定时刷新、零后台开销）。
struct WebWorkbenchHeaderButton: View {
    @Environment(AppModel.self) private var appModel
    @State private var showingPopover = false

    private var wb: WebWorkbenchController { appModel.webWorkbench }

    private var statusColor: Color {
        guard wb.isRunning else { return Theme.Status.neutral }
        if wb.lastError != nil { return Theme.Status.error }
        if wb.hasActivePublicEndpoint { return Theme.Status.positive }
        if wb.hasConnectingEndpoint { return Theme.Status.attention }
        return Theme.brand
    }

    private var labelText: String {
        guard wb.isRunning else { return "远程" }
        if wb.hasActivePublicEndpoint { return "远程在线" }
        if wb.hasConnectingEndpoint { return "连接中…" }
        return "仅本机"
    }

    var body: some View {
        Button {
            showingPopover.toggle()
        } label: {
            HStack(alignment: .center, spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
                Image(systemName: "globe")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(wb.isRunning ? Theme.textPrimary : Theme.textTertiary)
                Text(labelText)
                    .font(Theme.Font.headerMeta)
                    .foregroundStyle(wb.isRunning ? Theme.textPrimary : Theme.textSecondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(wb.isRunning ? Theme.surface : Theme.surface2.opacity(0.75))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(wb.isRunning ? Theme.borderStrong : Theme.border, lineWidth: 1)
            )
            .lineLimit(1)
            .fixedSize()
        }
        .buttonStyle(PaperPressButtonStyle())
        .help("远程 Web 工作台（\(wb.statusSummary)）：通过 Cloudflare 或 SSH 反向转发配合 2FA 验证码远程控制 TFA")
        .accessibilityLabel("远程 Web 工作台，\(wb.statusSummary)")
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            WebWorkbenchPopover()
                .environment(appModel)
        }
    }
}

/// 远程 Web 工作台控制浮层（380pt 纸面卡片）：总开关、Cloudflare 与 SSH 反向转发双通道入口、
/// 多入口智能二维码切换、本机回环端口配置、实时 6 位 2FA 验证码、验证器绑定、自启动与安全操作。
struct WebWorkbenchPopover: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var copiedPublicURL = false
    @State private var copiedSSHID: UUID?
    @State private var copiedLocalURL = false
    @State private var copiedInstallCmd = false
    @State private var copiedTOTPCode = false
    @State private var copiedTOTPSecret = false
    @State private var selectedQRKind: String?
    @State private var showingPortEditor = false
    @State private var portDraft = ""
    @State private var showingAuthenticatorSetup = false
    @State private var kickedEcho = false
    @State private var confirmResetSecrets = false
    @State private var showingLogs = false
    @State private var showingAddSSH = false

    private var wb: WebWorkbenchController { appModel.webWorkbench }

    var body: some View {
        let secrets = wb.secrets ?? wb.ensureSecrets()
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                headerRow

                if let err = wb.lastError, !err.isEmpty {
                    errorBanner(err)
                }

                if wb.isRunning {
                    dualChannelCard
                        .transition(Theme.Motion.reveal(edge: .top, reduceMotion: reduceMotion))
                } else {
                    idleHintCard
                }

                totpCard(secrets: secrets)

                settingsAndActionsSection
            }
            .padding(Theme.Space.xl)
        }
        .frame(width: 380)
        .frame(maxHeight: 660)
        .background(Theme.canvas)
        .alert("重置所有远程密钥？", isPresented: $confirmResetSecrets) {
            Button("重置密钥", role: .destructive) {
                Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                    wb.resetSecrets()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将重新生成入场令牌（?k=）与 2FA 密钥。旧链接、已绑定的验证器 App 以及所有已登录设备都会立即失效。")
        }
        .sheet(isPresented: $showingLogs) {
            WebWorkbenchLogSheet()
                .environment(appModel)
        }
        .sheet(isPresented: $showingAddSSH) {
            TunnelSheet(existing: nil, presetWorkbenchPort: wb.effectiveTargetPort)
                .environment(appModel)
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center, spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: 3) {
                Text("远程 Web 工作台")
                    .font(Theme.Font.headerTitle)
                    .foregroundStyle(Theme.textPrimary)
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                    Text(wb.statusSummary)
                        .font(Theme.Font.rowSubtitle)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: Theme.Space.sm)
            Toggle("", isOn: Binding(
                get: { wb.isRunning },
                set: { on in
                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                        wb.setEnabled(on)
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel("开启远程 Web 工作台")
        }
    }

    private var statusColor: Color {
        guard wb.isRunning else { return Theme.Status.neutral }
        if wb.lastError != nil { return Theme.Status.error }
        if wb.hasActivePublicEndpoint { return Theme.Status.positive }
        if wb.hasConnectingEndpoint { return Theme.Status.attention }
        return Theme.brand
    }

    // MARK: - Banners

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.Status.error)
                .padding(.top, 1)
            Text(message)
                .font(Theme.Font.rowSubtitle)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.md)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.md)
                .fill(Theme.Status.error.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.md)
                .stroke(Theme.Status.error.opacity(0.28), lineWidth: 1)
        )
    }

    private var missingCloudflaredInline: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.Status.attention)
                Text("未检测到 cloudflared（可仅用下方 SSH 转发）")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
            }
            HStack(spacing: Theme.Space.xs) {
                Text("brew install cloudflared")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.border, lineWidth: 1))
                    .textSelection(.enabled)
                Button(copiedInstallCmd ? "已复制" : "复制") {
                    copyToPasteboard("brew install cloudflared")
                    flashFlag($copiedInstallCmd)
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
                Spacer(minLength: 0)
                if wb.isRunning {
                    Button("重试") { wb.retryTunnel() }
                        .controlSize(.mini)
                        .buttonStyle(.borderless)
                }
            }
        }
        .padding(Theme.Space.sm)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.sm)
                .fill(Theme.Status.attention.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.sm)
                .stroke(Theme.Status.attention.opacity(0.26), lineWidth: 1)
        )
    }

    // MARK: - Idle Card

    private var idleHintCard: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("开启后在本机 127.0.0.1:\(wb.preferredPort) 启动 Web 工作台，支持 Cloudflare 公网链接或 SSH 反向转发到自己的服务器。")
                .font(Theme.Font.rowSubtitle)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("所有通道均受专属入场令牌（?k=）与下方 6 位 2FA 动态验证码双重保护。")
                .font(Theme.Font.rowSubtitle)
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Theme.Space.sm) {
                Button {
                    showingAddSSH = true
                } label: {
                    Label("添加 SSH 反向转发…", systemImage: "plus")
                        .font(Theme.Font.headerMeta)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                Spacer(minLength: 0)
                localPortBadge
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.lg)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg).stroke(Theme.border, lineWidth: 1))
    }

    // MARK: - Dual-Channel Connection Card

    private var dualChannelCard: some View {
        let endpoints = wb.activeSignedURLs
        let selectedEndpoint = resolveActiveQR(from: endpoints)

        return VStack(alignment: .leading, spacing: Theme.Space.md) {
            // ① Cloudflare 公网隧道
            cloudflareChannelSection

            Divider().overlay(Theme.border)

            // ② SSH 反向转发（固定服务器端口）
            sshChannelSection

            // ③ 智能扫码二维码（多入口自动提供胶囊切换器）
            if let ep = selectedEndpoint {
                Divider().overlay(Theme.border)

                VStack(spacing: Theme.Space.sm) {
                    if endpoints.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: Theme.Space.xs) {
                                ForEach(endpoints, id: \.kind) { item in
                                    let isSelected = item.kind == ep.kind
                                    Button {
                                        Theme.Motion.run(Theme.Motion.snap, reduceMotion: reduceMotion) {
                                            selectedQRKind = item.kind
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Circle()
                                                .fill(item.isConnected ? Theme.Status.positive : Theme.Status.attention)
                                                .frame(width: 5, height: 5)
                                            Text(item.label)
                                                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                                .lineLimit(1)
                                        }
                                        .foregroundStyle(isSelected ? Theme.onBrand : Theme.textSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(
                                            RoundedRectangle(cornerRadius: Theme.Radius.sm)
                                                .fill(isSelected ? Theme.brand : Theme.chrome)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: Theme.Radius.sm)
                                                .stroke(isSelected ? Theme.brand : Theme.border, lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(PaperPressButtonStyle())
                                }
                            }
                        }
                    }

                    WebWorkbenchQRCodeView(payload: ep.url, size: 132)
                    Text("手机扫码打开（\(ep.label)），再输入下方 6 位验证码登录")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
            }

            Divider().overlay(Theme.border)

            // ④ 本机回环地址与轻量端口修改
            localLoopbackFooter
        }
        .padding(Theme.Space.lg)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg).stroke(Theme.border, lineWidth: 1))
    }

    private var cloudflareChannelSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(alignment: .center, spacing: Theme.Space.sm) {
                Circle()
                    .fill(cloudflareDotColor)
                    .frame(width: 6, height: 6)
                Text("Cloudflare 公网隧道")
                    .font(Theme.Font.sectionHeader)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { wb.cloudflareEnabled },
                    set: { on in
                        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                            wb.cloudflareEnabled = on
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help(wb.cloudflareEnabled ? "关闭 Cloudflare 公网隧道（保留本地服务与 SSH 转发）" : "开启 Cloudflare 免账号公网隧道")
            }

            if !wb.cloudflareEnabled {
                Text("已关闭（仅通过 SSH 反向转发或本机回环访问）")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
            } else if !wb.cloudflaredAvailable {
                missingCloudflaredInline
            } else if let publicURL = wb.signedPublicURL {
                HStack(spacing: Theme.Space.xs) {
                    Text(publicURL)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        if let u = URL(string: publicURL) { NSWorkspace.shared.open(u) }
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                    .help("在浏览器打开 Cloudflare 公网工作台")

                    Button {
                        copyToPasteboard(publicURL)
                        flashFlag($copiedPublicURL)
                    } label: {
                        Image(systemName: copiedPublicURL ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11))
                            .foregroundStyle(copiedPublicURL ? Theme.Status.positive : Theme.textSecondary)
                    }
                    .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                    .help("复制含入场令牌的 Cloudflare 公网链接")
                }
                .padding(.horizontal, Theme.Space.sm)
                .padding(.vertical, 6)
                .background(Theme.chrome, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.border, lineWidth: 1))
            } else {
                HStack(spacing: Theme.Space.sm) {
                    ProgressView().controlSize(.small)
                    Text(tunnelConnectingMessage)
                        .font(Theme.Font.rowSubtitle)
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    if case .retrying = wb.tunnelState {
                        Button("重试") { wb.retryTunnel() }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    private var sshChannelSection: some View {
        let linked = wb.linkedSSHTunnels
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(alignment: .center, spacing: Theme.Space.sm) {
                Text("SSH 反向转发（固定服务器端口）")
                    .font(Theme.Font.sectionHeader)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Button {
                    showingAddSSH = true
                } label: {
                    Label("添加", systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
            }

            if linked.isEmpty {
                Text("可转发到自己的云服务器固定端口（如阿里云），无需 Cloudflare 也能稳定访问同一个 2FA 工作台。")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    ForEach(linked) { tunnel in
                        sshLinkedRow(tunnel)
                    }
                }
            }
        }
    }

    private func sshLinkedRow(_ tunnel: SSHTunnel) -> some View {
        let state = wb.sshTunnelState(tunnel)
        let signedURL = wb.signedSSHURL(for: tunnel)
        let displayHost = "\(tunnel.serverIP):\(tunnel.remotePort)"
        let title = tunnel.name.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: Theme.Space.xs) {
                Circle()
                    .fill(sshDotColor(state: state, enabled: tunnel.enabled))
                    .frame(width: 6, height: 6)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(title.isEmpty ? displayHost : title)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text(sshStatusLabel(state: state, enabled: tunnel.enabled))
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                    }
                    Text("http://\(displayHost)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                if let url = signedURL, tunnel.enabled {
                    Button {
                        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                    .help("在浏览器打开 \(url)")

                    Button {
                        copyToPasteboard(url)
                        flashCopiedSSH(tunnel.id)
                    } label: {
                        Image(systemName: copiedSSHID == tunnel.id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11))
                            .foregroundStyle(copiedSSHID == tunnel.id ? Theme.Status.positive : Theme.textSecondary)
                    }
                    .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                    .help("复制含入场令牌的 SSH 转发链接")
                }

                Toggle("", isOn: Binding(
                    get: { tunnel.enabled },
                    set: { appModel.setTunnelEnabled(tunnel, $0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }

            if !tunnel.gatewayPorts {
                Text("未开外网访问，仅服务器本机或 Nginx 反代可达")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.Status.attention)
                    .padding(.leading, 12)
            }
        }
        .padding(.horizontal, Theme.Space.sm)
        .padding(.vertical, 6)
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.border, lineWidth: 1))
    }

    private var localLoopbackFooter: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.sm) {
                Text("本机地址")
                    .font(Theme.Font.rowSubtitle)
                    .foregroundStyle(Theme.textTertiary)
                Text("127.0.0.1:\(wb.effectiveTargetPort)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                if wb.isRunning && wb.localPort > 0 && wb.localPort != wb.preferredPort {
                    Text("(回退)")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.Status.attention)
                }
                Spacer()
                Button(showingPortEditor ? "收起" : "改端口") {
                    Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                        if !showingPortEditor {
                            portDraft = "\(wb.preferredPort)"
                        }
                        showingPortEditor.toggle()
                    }
                }
                .font(.system(size: 11))
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.textSecondary)

                if let localURL = wb.localSignedURL {
                    Button {
                        if let u = URL(string: localURL) { NSWorkspace.shared.open(u) }
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                    .help("打开本机工作台地址")

                    Button {
                        copyToPasteboard(localURL)
                        flashFlag($copiedLocalURL)
                    } label: {
                        Image(systemName: copiedLocalURL ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11))
                            .foregroundStyle(copiedLocalURL ? Theme.Status.positive : Theme.textSecondary)
                    }
                    .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 5))
                    .help("复制本机专属地址")
                }
            }

            if showingPortEditor {
                HStack(spacing: Theme.Space.xs) {
                    TextField("1024-65535", text: $portDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 92)
                    Button("应用并同步隧道") {
                        if let p = parsedPortDraft {
                            Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                                wb.updatePreferredPort(p, updateLinkedTunnels: true)
                                showingPortEditor = false
                            }
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .disabled(parsedPortDraft == nil)
                    Spacer(minLength: 0)
                }
                .transition(Theme.Motion.reveal(edge: .top, reduceMotion: reduceMotion))
            }
        }
    }

    private var localPortBadge: some View {
        Text("本地 :\(wb.preferredPort)")
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(Theme.textTertiary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Theme.chrome, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.border, lineWidth: 1))
    }

    private var parsedPortDraft: Int? {
        guard let n = Int(portDraft.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(n) else {
            return nil
        }
        return n
    }

    private func resolveActiveQR(
        from endpoints: [(label: String, kind: String, url: String, isConnected: Bool)]
    ) -> (label: String, kind: String, url: String, isConnected: Bool)? {
        guard !endpoints.isEmpty else { return nil }
        if let kind = selectedQRKind, let hit = endpoints.first(where: { $0.kind == kind }) {
            return hit
        }
        return endpoints.first(where: { $0.isConnected }) ?? endpoints.first
    }

    private var cloudflareDotColor: Color {
        guard wb.cloudflareEnabled else { return Theme.Status.neutral }
        switch wb.tunnelState {
        case .running: return Theme.Status.positive
        case .connecting, .retrying: return Theme.Status.attention
        case .stopped: return Theme.Status.neutral
        }
    }

    private func sshDotColor(state: TunnelState, enabled: Bool) -> Color {
        guard enabled else { return Theme.Status.neutral }
        switch state {
        case .running: return Theme.Status.positive
        case .connecting: return Theme.brand
        case .retrying: return Theme.Status.attention
        case .stopped: return Theme.Status.neutral
        }
    }

    private func sshStatusLabel(state: TunnelState, enabled: Bool) -> String {
        guard enabled else { return "已停用" }
        switch state {
        case .running: return "已连接"
        case .connecting: return "连接中…"
        case .retrying: return "重连中…"
        case .stopped: return "未连接"
        }
    }

    private var tunnelConnectingMessage: String {
        switch wb.tunnelState {
        case .retrying(let reason):
            return reason.isEmpty ? "隧道重连中…" : "隧道重连中：\(reason)"
        default:
            return "正在分配 Cloudflare 公网地址…"
        }
    }

    // MARK: - Live TOTP Card (TimelineView active ONLY while popover is open)

    private func totpCard(secrets: WebWorkbenchSecrets) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let rawCode = TOTPGenerator.code(secretBase32: secrets.totpSecret, date: context.date) ?? "------"
                let remaining = TOTPGenerator.secondsRemaining(date: context.date)
                let formatted = formatTOTP(rawCode)
                let progress = CGFloat(remaining) / 30.0

                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    HStack(alignment: .center) {
                        Text("当前登录验证码 (2FA)")
                            .font(Theme.Font.sectionHeader)
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("\(remaining)s")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(remaining <= 5 ? Theme.Status.attention : Theme.textTertiary)
                    }

                    HStack(alignment: .center, spacing: Theme.Space.md) {
                        Button {
                            copyToPasteboard(rawCode)
                            flashFlag($copiedTOTPCode)
                        } label: {
                            Text(formatted)
                                .font(.system(size: 24, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Theme.textPrimary)
                                .tracking(2)
                        }
                        .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 6))
                        .help("点击复制 6 位验证码")

                        Spacer()

                        Text(copiedTOTPCode ? "已复制" : "点击复制")
                            .font(Theme.Font.rowSubtitle)
                            .foregroundStyle(copiedTOTPCode ? Theme.Status.positive : Theme.textTertiary)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Theme.surface2)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(remaining <= 5 ? Theme.Status.attention : Theme.brand)
                                .frame(width: max(0, geo.size.width * progress))
                                .animation(Theme.Motion.value(Theme.Motion.micro, reduceMotion: reduceMotion), value: remaining)
                        }
                    }
                    .frame(height: 3)
                }
            }

            Divider().overlay(Theme.border)

            Button {
                Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                    showingAuthenticatorSetup.toggle()
                }
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: showingAuthenticatorSetup ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 12)
                    Text("绑定验证器 App (2FA)")
                        .font(Theme.Font.rowSubtitle.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Text("1Password / Google Authenticator")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PaperPressButtonStyle())

            if showingAuthenticatorSetup {
                VStack(spacing: Theme.Space.sm) {
                    WebWorkbenchQRCodeView(payload: wb.totpURI(for: secrets), size: 120)
                    Text("用验证器 App 扫描上方二维码，外出时无需看电脑也能生成验证码。")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: Theme.Space.xs) {
                        Text(secrets.totpSecret)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button(copiedTOTPSecret ? "已复制" : "复制密钥") {
                            copyToPasteboard(secrets.totpSecret)
                            flashFlag($copiedTOTPSecret)
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, Theme.Space.sm)
                    .padding(.vertical, 5)
                    .background(Theme.chrome, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(Theme.border, lineWidth: 1))
                }
                .frame(maxWidth: .infinity)
                .padding(.top, Theme.Space.xs)
                .transition(Theme.Motion.reveal(edge: .top, reduceMotion: reduceMotion))
            }
        }
        .padding(Theme.Space.lg)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg).stroke(Theme.border, lineWidth: 1))
    }

    // MARK: - Settings & Security Actions

    private var settingsAndActionsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Toggle(isOn: Binding(
                get: { wb.autoStart },
                set: { wb.autoStart = $0 }
            )) {
                Text("随 TFA 启动自动开启")
                    .font(Theme.Font.rowSubtitle)
                    .foregroundStyle(Theme.textPrimary)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            HStack(spacing: Theme.Space.sm) {
                Button {
                    wb.kickAllDevices()
                    flashFlag($kickedEcho)
                } label: {
                    Text(kickedEcho ? "已踢出全部设备" : "踢出所有设备")
                        .font(Theme.Font.headerMeta)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    confirmResetSecrets = true
                } label: {
                    Text("重置密钥")
                        .font(Theme.Font.headerMeta)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)

                Spacer(minLength: 0)

                Button {
                    showingLogs = true
                } label: {
                    Label("日志", systemImage: "doc.text.magnifyingglass")
                        .font(Theme.Font.headerMeta)
                }
                .controlSize(.small)
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.textSecondary)
                .help("查看远程工作台隧道日志")
            }
        }
        .padding(Theme.Space.lg)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg).stroke(Theme.border, lineWidth: 1))
    }

    // MARK: - Helpers

    private func formatTOTP(_ raw: String) -> String {
        guard raw.count == 6 else { return raw }
        let idx = raw.index(raw.startIndex, offsetBy: 3)
        return "\(raw[..<idx]) \(raw[idx...])"
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func flashFlag(_ binding: Binding<Bool>) {
        Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) {
            binding.wrappedValue = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) {
                binding.wrappedValue = false
            }
        }
    }

    private func flashCopiedSSH(_ id: UUID) {
        Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) {
            copiedSSHID = id
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if copiedSSHID == id {
                Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) {
                    copiedSSHID = nil
                }
            }
        }
    }
}

/// CoreImage 无锯齿二维码视图（始终保留白色留白底，保证深色模式下扫码器稳定识别）。
struct WebWorkbenchQRCodeView: View {
    let payload: String
    var size: CGFloat = 132

    private static let context = CIContext()

    private var qrImage: NSImage? {
        guard !payload.isEmpty, let data = payload.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cg = Self.context.createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: output.extent.size)
    }

    var body: some View {
        Group {
            if let img = qrImage {
                Image(nsImage: img)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .padding(8)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.md)
                            .stroke(Theme.border, lineWidth: 1)
                    )
            } else {
                RoundedRectangle(cornerRadius: Theme.Radius.md)
                    .fill(Theme.chrome)
                    .frame(width: size + 16, height: size + 16)
                    .overlay {
                        Text("无法生成二维码")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                    }
            }
        }
    }
}

/// 远程 Web 工作台隧道连接日志 Sheet（供浮层与「隧道」面板共用）。
struct WebWorkbenchLogSheet: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss

    private var lines: [String] { appModel.webWorkbench.logs }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text("连接日志 · 远程 Web 工作台")
                    .font(Theme.Font.headerTitle)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Button("清空") { appModel.webWorkbench.clearLogs() }
                    .buttonStyle(.borderless)
                    .disabled(lines.isEmpty)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if lines.isEmpty {
                            Text("暂无日志。开启远程 Web 工作台后，这里会实时显示 Cloudflare 隧道分配过程与异常信息。")
                                .font(.callout)
                                .foregroundStyle(Theme.textSecondary)
                        } else {
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(Theme.textPrimary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Color.clear.frame(height: 1).id("bottom")
                        }
                    }
                    .padding(Theme.Space.sm)
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.canvas))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border))
                .onChange(of: lines.count) { proxy.scrollTo("bottom", anchor: .bottom) }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 640, height: 460)
    }
}
