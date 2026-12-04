import AppKit
import SwiftUI
import SuperagentCore
import UniformTypeIdentifiers

// MARK: - 智能粘贴与拖拽暂存处理器（纯逻辑与 NSPasteboard 解耦，可独立单测）

enum InputComposerPasteAction: Equatable, Sendable {
    case stagedAttachments([InputAttachment])
    case insertPlainText(String)
    case none
}

@MainActor
enum InputComposerPasteHandler {
    private static let screenshotStampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HHmmss"
        return f
    }()

    static func screenshotFilename(now: Date = Date()) -> String {
        "截图-\(screenshotStampFormatter.string(from: now)).png"
    }

    /// 判断剪贴板是否包含可由输入舱处理的有效内容（文件 URL、截图图片或纯文本）。
    static func canHandle(_ pasteboard: NSPasteboard) -> Bool {
        if !extractLocalFileURLs(from: pasteboard).isEmpty {
            return true
        }
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return true
        }
        return extractPNGImageData(from: pasteboard) != nil
    }

    /// 解析 `NSPasteboard` 并执行无损分流：
    /// 1. 若剪贴板含本地文件/目录 URL（如 Finder 复制），优先转为 `InputAttachment`；
    /// 2. 若无纯文本且含截图/图片（`.png` / `.tiff` / `NSImage`），自动转为 PNG 落盘 `~/.tfa/inbox/` 并生成图片附件；
    /// 3. 否则按纯文本提取，100% 保留多行换行 `\n`、缩进与 Markdown 代码块。
    static func handlePasteboard(
        _ pasteboard: NSPasteboard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) -> InputComposerPasteAction {
        let fileURLs = extractLocalFileURLs(from: pasteboard)
        if !fileURLs.isEmpty {
            let staged = fileURLs.compactMap { url in
                try? InputPipeStore.stageFileURL(url, copyIntoInbox: false, environment: environment, now: now)
            }
            if !staged.isEmpty {
                return .stagedAttachments(staged)
            }
        }

        let plainText = pasteboard.string(forType: .string)
        let hasPlainText = (plainText?.isEmpty == false)

        if !hasPlainText, let pngData = extractPNGImageData(from: pasteboard) {
            let filename = screenshotFilename(now: now)
            if let attachment = try? InputPipeStore.stageData(
                pngData,
                preferredName: filename,
                kind: .image,
                environment: environment,
                now: now
            ) {
                return .stagedAttachments([attachment])
            }
        }

        if let plainText, !plainText.isEmpty {
            return .insertPlainText(normalizeMultilineText(plainText))
        }

        return .none
    }

    /// 归一化换行符（`\r\n` / `\r` → `\n`），绝不压平多行文本、缩进或围栏代码块。
    nonisolated static func normalizeMultilineText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// 将拖入的本地文件/目录 URL 列表转为附件，并按标准化路径与已有附件去重。
    nonisolated static func stageDroppedURLs(
        _ urls: [URL],
        existing: [InputAttachment],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) -> [InputAttachment] {
        var seenPaths = Set(existing.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path })
        var added: [InputAttachment] = []
        for rawURL in urls where rawURL.isFileURL {
            let canonical = rawURL.standardizedFileURL.path
            guard !canonical.isEmpty, !seenPaths.contains(canonical) else { continue }
            if let att = try? InputPipeStore.stageFileURL(rawURL, copyIntoInbox: false, environment: environment, now: now) {
                seenPaths.insert(canonical)
                added.append(att)
            }
        }
        return added
    }

    /// 将原始图片二进制（PNG / TIFF / 位图数据）转换为标准 PNG `Data` 并落盘为图片附件。
    nonisolated static func stageImageData(
        _ rawImageData: Data,
        preferredPrefix: String = "截图",
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) -> InputAttachment? {
        guard let png = convertToPNGData(rawImageData) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HHmmss"
        let name = "\(preferredPrefix)-\(formatter.string(from: now)).png"
        return try? InputPipeStore.stageData(png, preferredName: name, kind: .image, environment: environment, now: now)
    }

    private static func extractLocalFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return urls.filter { $0.isFileURL && !$0.path.isEmpty }
    }

    private static func extractPNGImageData(from pasteboard: NSPasteboard) -> Data? {
        if let png = pasteboard.data(forType: .png), !png.isEmpty {
            return png
        }
        if let tiff = pasteboard.data(forType: .tiff), let converted = convertToPNGData(tiff) {
            return converted
        }
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let converted = convertToPNGData(tiff) {
            return converted
        }
        return nil
    }

    nonisolated static func convertToPNGData(_ data: Data) -> Data? {
        // PNG 魔数：\x89PNG\r\n\x1a\n
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        if data.count >= 8, Array(data.prefix(8)) == pngSignature {
            return data
        }
        guard let rep = NSBitmapImageRep(data: data) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

// MARK: - 上下文选择辅助模型与输入信封构建器（纯函数，可测）

enum InputComposerScopeSelection: Equatable, Sendable {
    /// 默认跟随左侧栏或当前清单筛选的项目目录。
    case followFilter
    /// 用户在 `@ 项目` 菜单或面板中显式选定的目录。
    case explicit(String)
    /// 用户主动点 `×` 移除了当前项目限定。
    case cleared

    func resolvedScope(activeFilter: String?) -> String {
        switch self {
        case .followFilter:
            return Self.cleanPath(activeFilter)
        case .explicit(let path):
            return Self.cleanPath(path)
        case .cleared:
            return ""
        }
    }

    private static func cleanPath(_ raw: String?) -> String {
        guard var p = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty else {
            return ""
        }
        while p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        return p
    }
}

struct InputComposerProjectOption: Identifiable, Equatable, Sendable {
    var id: String { path }
    let name: String
    let path: String
}

enum InputComposerContextBuilder {
    /// 汇总已知项目列表（工作区登记项目 + 历史任务出现过的 `scope` + 当前筛选目录），去重并过滤家目录与根目录。
    static func collectProjects(
        workspacePaths: [String],
        taskScopes: [String],
        activeFilter: String?,
        selectedWorkspacePath: String?,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [InputComposerProjectOption] {
        var orderedPaths: [String] = []
        var seen = Set<String>()

        func appendIfValid(_ raw: String?) {
            guard var p = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty else { return }
            if p == "~" {
                p = homeDirectory
            } else if p.hasPrefix("~/") {
                p = homeDirectory + String(p.dropFirst(1))
            }
            while p.count > 1 && p.hasSuffix("/") {
                p.removeLast()
            }
            guard p != "/", p != homeDirectory, !seen.contains(p) else { return }
            seen.insert(p)
            orderedPaths.append(p)
        }

        appendIfValid(activeFilter)
        appendIfValid(selectedWorkspacePath)
        for p in workspacePaths { appendIfValid(p) }

        var extraScopes: [String] = []
        for s in taskScopes {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { extraScopes.append(trimmed) }
        }
        extraScopes.sort {
            WorklistSections.projectName($0).localizedStandardCompare(WorklistSections.projectName($1)) == .orderedAscending
        }
        for s in extraScopes { appendIfValid(s) }

        return orderedPaths.map { path in
            InputComposerProjectOption(name: WorklistSections.projectName(path), path: path)
        }
    }

    /// 根据当前输入内容、分流模式与自动派单开关生成主提交按钮文案。
    static func submitButtonTitle(
        text: String,
        hasAttachments: Bool,
        mode: InputRouteMode,
        autoAssign: Bool,
        isSending: Bool
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isOrgJoin = !hasAttachments && OrgJoinSpec.parse(trimmed) != nil
        if isSending {
            return isOrgJoin ? "接入中…" : "发送中…"
        }
        if isOrgJoin {
            return "立即接入组织"
        }
        if mode == .quickAnswer {
            return "问主管"
        }
        if autoAssign {
            return "拆单并派发"
        }
        return "发给主管"
    }

    /// 解析持久化的速度档位键值，未知值安全回退到 `.fastAgy`（预热极速）。
    static func resolveSpeedProfile(_ rawValue: String) -> InputSpeedProfile {
        InputSpeedProfile(rawValue: rawValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .fastAgy
    }

    /// 速度档位胶囊展示文案。
    static func speedProfileCapsuleTitle(_ profile: InputSpeedProfile) -> String {
        switch profile {
        case .fastAgy:
            return "⚡ 极速"
        case .localAxis:
            return "🖥 本机 Axis"
        case .globalModel:
            return "⚙️ 全局模型"
        }
    }

    /// 速度档位下拉菜单项完整文案。
    static func speedProfileMenuTitle(_ profile: InputSpeedProfile) -> String {
        switch profile {
        case .fastAgy:
            return "⚡ 预热极速（推荐 · Hydrogen 流式）"
        case .localAxis:
            return "🖥 本机 Axis（127.0.0.1:1234 毫秒流式）"
        case .globalModel:
            return "⚙️ 跟随全局模型"
        }
    }

    /// 组装多模态输入信封：保留原始多行 Markdown 换行、去重排序关联引用并携带速度档位。
    static func buildEnvelope(
        text: String,
        scope: String,
        referencedTasks: [Int64],
        referencedKnowledge: [KnowledgeRef],
        attachments: [InputAttachment],
        autoAssign: Bool,
        mode: InputRouteMode,
        speedProfile: InputSpeedProfile = .fastAgy
    ) -> InputEnvelope {
        let normalizedText = InputComposerPasteHandler.normalizeMultilineText(text)
        var uniqueTasks: [Int64] = []
        for tid in referencedTasks where !uniqueTasks.contains(tid) {
            uniqueTasks.append(tid)
        }
        var uniqueKnowledge: [KnowledgeRef] = []
        for ref in referencedKnowledge where !uniqueKnowledge.contains(ref) {
            uniqueKnowledge.append(ref)
        }
        return InputEnvelope(
            text: normalizedText,
            scope: scope.trimmingCharacters(in: .whitespacesAndNewlines),
            referencedTasks: uniqueTasks,
            referencedKnowledge: uniqueKnowledge,
            attachments: attachments,
            autoAssign: autoAssign,
            mode: mode,
            speedProfile: speedProfile
        )
    }

    /// 提取速答卡顶栏展示的单行提问摘要（过滤附加的上下文标记块并去噪）。
    static func questionSummary(_ rawQuestion: String, maxLength: Int = 56) -> String {
        let normalized = InputComposerPasteHandler.normalizeMultilineText(rawQuestion)
        let corePart = normalized.components(separatedBy: "\n### 上下文标记").first
            ?? normalized.components(separatedBy: "\n### 附带材料").first
            ?? normalized
        let firstNonEmpty = corePart
            .split(whereSeparator: \.isNewline)
            .map { MarkdownPlainText.strip(String($0)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "刚才的提问"
        if firstNonEmpty.count > maxLength {
            return String(firstNonEmpty.prefix(maxLength)) + "…"
        }
        return firstNonEmpty
    }

    /// 判断回车事件是否应触发提交（无修饰键且未处于中文输入法候选上屏态）。
    static func shouldSubmitOnReturn(modifierFlags: NSEvent.ModifierFlags, hasMarkedText: Bool) -> Bool {
        guard !hasMarkedText else { return false }
        let relevant = modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        if relevant.contains(.shift) || relevant.contains(.option) || relevant.contains(.control) {
            return false
        }
        return relevant.isEmpty || relevant == .command
    }
}

// MARK: - AppKit 自适应多行富输入框（NSTextView + NSScrollView）

struct InputComposerTextView: NSViewRepresentable {
    static let minHeight: CGFloat = 24
    static let maxHeight: CGFloat = 132

    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    @Binding var isFocused: Bool
    var placeholder: String
    var isDisabled: Bool = false
    var onSubmit: () -> Void
    var onEscape: () -> Void
    var onPasteAttachments: ([InputAttachment]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> ComposerScrollContainerView {
        let container = ComposerScrollContainerView(
            minHeight: Self.minHeight,
            maxHeight: Self.maxHeight
        )
        let textView = container.composerTextView
        textView.delegate = context.coordinator
        textView.placeholderString = placeholder
        textView.isEditable = !isDisabled
        textView.isSelectable = true
        textView.string = text

        let coordinator = context.coordinator
        textView.onReturnSubmit = { [weak coordinator] in
            coordinator?.parent.onSubmit()
        }
        textView.onEscapePress = { [weak coordinator] in
            coordinator?.parent.onEscape()
        }
        textView.onPasteStagedAttachments = { [weak coordinator] items in
            coordinator?.parent.onPasteAttachments(items)
        }
        textView.onFocusChange = { [weak coordinator] focused in
            guard let coordinator, coordinator.parent.isFocused != focused else { return }
            DispatchQueue.main.async {
                if coordinator.parent.isFocused != focused {
                    coordinator.parent.isFocused = focused
                }
            }
        }
        container.onMeasuredHeightChange = { [weak coordinator] newHeight in
            guard let coordinator else { return }
            if abs(coordinator.parent.measuredHeight - newHeight) > 0.5 {
                DispatchQueue.main.async {
                    if abs(coordinator.parent.measuredHeight - newHeight) > 0.5 {
                        coordinator.parent.measuredHeight = newHeight
                    }
                }
            }
        }

        container.refreshHeightIfNeeded()
        return container
    }

    func updateNSView(_ nsView: ComposerScrollContainerView, context: Context) {
        context.coordinator.parent = self
        let textView = nsView.composerTextView

        if textView.placeholderString != placeholder {
            textView.placeholderString = placeholder
            textView.needsDisplay = true
        }

        let editable = !isDisabled
        if textView.isEditable != editable {
            textView.isEditable = editable
        }

        textView.applyThemeColors()

        // 仅当非 IME 组合输入态且外部绑定值与当前文本不同时同步，避免打断中文输入法选词。
        if !textView.hasMarkedText() && textView.string != text {
            context.coordinator.isProgrammaticMutation = true
            textView.string = text
            // 清空文本后将光标归零并滚回顶部
            if text.isEmpty {
                textView.setSelectedRange(NSRange(location: 0, length: 0))
                textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
            }
            context.coordinator.isProgrammaticMutation = false
            textView.needsDisplay = true
            nsView.refreshHeightIfNeeded()
        }

        if let window = textView.window {
            let currentlyFirst = (window.firstResponder === textView)
            let coordinator = context.coordinator
            if isFocused && !currentlyFirst && editable {
                DispatchQueue.main.async { [weak coordinator, weak textView] in
                    guard let coordinator, let textView,
                          coordinator.parent.isFocused,
                          let w = textView.window,
                          w.firstResponder !== textView else { return }
                    w.makeFirstResponder(textView)
                }
            } else if !isFocused && currentlyFirst {
                DispatchQueue.main.async { [weak coordinator, weak textView] in
                    guard let coordinator, let textView,
                          !coordinator.parent.isFocused,
                          let w = textView.window,
                          w.firstResponder === textView else { return }
                    w.makeFirstResponder(nil)
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: InputComposerTextView
        var isProgrammaticMutation = false

        init(parent: InputComposerTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticMutation,
                  let textView = notification.object as? ComposerNSTextView else { return }
            let updated = textView.string
            if parent.text != updated {
                parent.text = updated
            }
            textView.needsDisplay = true
            if let scroll = textView.enclosingScrollView as? ComposerScrollContainerView {
                scroll.refreshHeightIfNeeded()
            }
        }

        func textDidBeginEditing(_ notification: Notification) {
            if !parent.isFocused {
                parent.isFocused = true
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            if parent.isFocused {
                parent.isFocused = false
            }
        }
    }
}

/// 承载 `ComposerNSTextView` 的透明自适应滚动视图：≤ 最大高度时隐藏滚动条，超出后内部平滑滚动。
@MainActor
final class ComposerScrollContainerView: NSScrollView {
    let composerTextView: ComposerNSTextView
    let minHeight: CGFloat
    let maxHeight: CGFloat
    var onMeasuredHeightChange: ((CGFloat) -> Void)?
    private var lastReportedHeight: CGFloat = 0

    init(minHeight: CGFloat, maxHeight: CGFloat) {
        self.minHeight = minHeight
        self.maxHeight = maxHeight

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(containerSize: NSSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        self.composerTextView = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: minHeight), textContainer: textContainer)
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: minHeight))

        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        documentView = composerTextView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshHeightIfNeeded()
    }

    override func layout() {
        super.layout()
        let targetWidth = contentSize.width
        if targetWidth > 0 && abs(composerTextView.frame.width - targetWidth) > 0.5 {
            composerTextView.frame.size.width = targetWidth
            composerTextView.textContainer?.containerSize = NSSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        refreshHeightIfNeeded()
    }

    func refreshHeightIfNeeded() {
        let rawHeight = composerTextView.unclampedContentHeight(minimum: minHeight)
        let shouldScroll = rawHeight > maxHeight + 0.5
        if hasVerticalScroller != shouldScroll {
            hasVerticalScroller = shouldScroll
        }
        let clamped = min(max(rawHeight, minHeight), maxHeight)
        if abs(clamped - lastReportedHeight) > 0.5 {
            lastReportedHeight = clamped
            onMeasuredHeightChange?(clamped)
        }
    }
}

/// 纸面工作台多行编辑器内核：拦截 Return / Shift+Return / Option+Return / Escape 与 `⌘V` 智能粘贴。
@MainActor
final class ComposerNSTextView: NSTextView {
    var placeholderString: String = ""
    var onReturnSubmit: (() -> Void)?
    var onEscapePress: (() -> Void)?
    var onPasteStagedAttachments: (([InputAttachment]) -> Void)?
    var onFocusChange: ((Bool) -> Void)?

    private static let editorFont = NSFont.systemFont(ofSize: 13.5, weight: .regular)
    private static let paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2.5
        return style
    }()

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configureEditor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureEditor() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFindBar = false
        drawsBackground = false
        backgroundColor = .clear

        isVerticallyResizable = true
        isHorizontallyResizable = false
        minSize = NSSize(width: 0, height: InputComposerTextView.minHeight)
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        autoresizingMask = [.width]
        textContainerInset = NSSize(width: 0, height: 3)

        // 禁用破坏代码/命令行参数的智能标点与破折号替换
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticDataDetectionEnabled = false

        font = Self.editorFont
        defaultParagraphStyle = Self.paragraphStyle
        applyThemeColors()

        // 注销 NSTextView 默认拖拽接收器，让拖入的文件/截图直接穿透给外层输入舱 `.onDrop` 统一高亮并加入胶囊栏
        unregisterDraggedTypes()
    }

    func applyThemeColors() {
        let ink = NSColor(Theme.textPrimary)
        textColor = ink
        insertionPointColor = NSColor(Theme.brand)
        typingAttributes = [
            .font: Self.editorFont,
            .foregroundColor: ink,
            .paragraphStyle: Self.paragraphStyle,
        ]
    }

    func unclampedContentHeight(minimum: CGFloat) -> CGFloat {
        guard let layoutManager = self.layoutManager, let textContainer = self.textContainer else {
            return minimum
        }
        layoutManager.ensureLayout(for: textContainer)
        let singleLine = ceil(layoutManager.defaultLineHeight(for: Self.editorFont) + Self.paragraphStyle.lineSpacing)
        let textHeight: CGFloat
        if string.isEmpty && !hasMarkedText() {
            textHeight = singleLine
        } else {
            let used = layoutManager.usedRect(for: textContainer).height
            textHeight = max(used, singleLine)
        }
        return ceil(textHeight + textContainerInset.height * 2)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange?(false) }
        return ok
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        var types = super.readablePasteboardTypes
        for extra in [NSPasteboard.PasteboardType.fileURL, .png, .tiff] where !types.contains(extra) {
            types.append(extra)
        }
        return types
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:)) {
            return isEditable && InputComposerPasteHandler.canHandle(NSPasteboard.general)
        }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        switch InputComposerPasteHandler.handlePasteboard(NSPasteboard.general) {
        case .stagedAttachments(let items):
            onPasteStagedAttachments?(items)
        case .insertPlainText(let plain):
            insertText(plain, replacementRange: selectedRange())
        case .none:
            super.pasteAsPlainText(sender)
        }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        guard isEditable else { return }
        if let raw = NSPasteboard.general.string(forType: .string), !raw.isEmpty {
            insertText(InputComposerPasteHandler.normalizeMultilineText(raw), replacementRange: selectedRange())
        } else {
            super.pasteAsPlainText(sender)
        }
    }

    override func keyDown(with event: NSEvent) {
        // 中文输入法等 IME 组合态下绝不拦截回车与 Esc，交由系统候选窗处理上屏
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        let keyCode = event.keyCode
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])

        // Return (36) 或小键盘 Enter (76)
        if keyCode == 36 || keyCode == 76 {
            if flags.contains(.shift) || flags.contains(.option) {
                insertNewlineIgnoringFieldEditor(nil)
                return
            }
            if InputComposerContextBuilder.shouldSubmitOnReturn(modifierFlags: event.modifierFlags, hasMarkedText: false) {
                onReturnSubmit?()
                return
            }
        }

        // Escape (53)
        if keyCode == 53 && flags.isEmpty {
            onEscapePress?()
            window?.makeFirstResponder(nil)
            return
        }

        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholderString.isEmpty else { return }
        let origin = textContainerOrigin
        let availableWidth = max(0, bounds.width - origin.x * 2 - 4)
        let rect = NSRect(x: origin.x, y: origin.y, width: availableWidth, height: max(20, bounds.height - origin.y))
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.editorFont,
            .foregroundColor: NSColor(Theme.textTertiary),
            .paragraphStyle: style,
        ]
        (placeholderString as NSString).draw(in: rect, withAttributes: attrs)
    }
}

// MARK: - 自适应流式胶囊布局（上下文胶囊栏专用，零外部重名）

struct InputComposerFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = arrange(maxWidth: proposal.width ?? .infinity, subviews: subviews)
        return result.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(maxWidth: bounds.width, subviews: subviews)
        for (idx, subview) in subviews.enumerated() where idx < result.frames.count {
            let f = result.frames[idx]
            subview.place(
                at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY),
                proposal: ProposedViewSize(width: f.width, height: f.height)
            )
        }
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        guard !subviews.isEmpty else { return (.zero, []) }
        let limit = maxWidth.isFinite && maxWidth > 0 ? maxWidth : .greatestFiniteMagnitude
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)

        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let ideal = subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
            let w = min(ideal.width, limit)
            let h = ideal.height

            if x > 0 && x + w > limit {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }

            frames.append(CGRect(x: x, y: y, width: w, height: h))
            usedWidth = max(usedWidth, x + w)
            x += w + horizontalSpacing
            rowHeight = max(rowHeight, h)
        }

        return (CGSize(width: usedWidth, height: y + rowHeight), frames)
    }
}
